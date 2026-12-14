import AppKit
import CoreAudio
import Foundation
import ScriptingBridge
import ServiceManagement

// MARK: - Core Audio microphone process reader (does not open the mic; no NSMicrophoneUsageDescription needed)

enum MicProbe {
    private static func property<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ initial: T) -> T? {
        var addr = AudioObjectPropertyAddress(
            mSelector: sel,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let err = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0)
        }
        return err == noErr ? value : nil
    }

    static func activeMicBundleIDs() -> [String] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }

        var users: [String] = []
        for id in ids {
            guard let running: UInt32 = property(id, kAudioProcessPropertyIsRunningInput, UInt32(0)),
                  running != 0 else { continue }
            if let cf: CFString = property(id, kAudioProcessPropertyBundleID, "" as CFString) {
                let s = cf as String
                if !s.isEmpty { users.append(s) }
            }
        }
        return users.sorted()
    }
}

// MARK: - Timestamped file logger (~/Library/Logs/hush.log)

final class HushLogger: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.jjux.hush.log")
    private let logURL: URL
    private let df: DateFormatter

    init() {
        let logsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        self.logURL = logsDir.appendingPathComponent("hush.log")
        self.df = DateFormatter()
        self.df.dateFormat = "HH:mm:ss.SSS"
    }

    func log(_ message: String) {
        let line = "[\(df.string(from: Date()))] \(message)\n"
        queue.async { [logURL] in
            guard let data = line.data(using: .utf8) else { return }
            if FileManager.default.fileExists(atPath: logURL.path),
               let handle = try? FileHandle(forWritingTo: logURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: logURL, options: .atomic)
            }
        }
    }
}

// MARK: - ScriptingBridge Chrome interface (targets real GUI Chrome by PID, ignoring headless QA instances)

@objc private protocol SBChromeTab {
    @objc optional var id: Any { get }
    @objc optional var URL: String { get }
    @objc optional var title: String { get }
    @objc optional func executeJavascript(_ javascript: String) -> Any
}

@objc private protocol SBChromeWindow {
    @objc optional var activeTab: SBChromeTab { get }
    @objc optional var tabs: SBElementArray { get }
}

@objc private protocol SBChromeApplication {
    @objc optional var windows: SBElementArray { get }
}

private final class ChromeSBErrorDelegate: NSObject, SBApplicationDelegate {
    var lastError: NSError?

    func eventDidFail(_ event: UnsafePointer<AppleEvent>, withError error: Error) -> Any? {
        lastError = error as NSError
        return nil
    }
}

// MARK: - Media controller (runs on background serial queue; never blocks main thread)

struct ChromeHit {
    let tabID: String
    let label: String
}

final class TokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    func set(_ token: UInt64) {
        lock.lock()
        value = token
        lock.unlock()
    }

    func isActive(_ token: UInt64) -> Bool {
        lock.lock()
        let active = (value == token)
        lock.unlock()
        return active
    }
}

final class MediaController: @unchecked Sendable {
    private let logger: HushLogger
    private let chromePauseJS = """
    (function(){var n=0,liveHost=/(^|\\.)twitch\\.tv$/i.test(location.hostname);document.querySelectorAll('video,audio').forEach(function(m){if(!m.paused&&!m.ended&&!m.muted&&m.volume>0){if(liveHost||!isFinite(m.duration)){m.muted=true;m.dataset.hush='mute';}else{m.pause();m.dataset.hush='pause';}n++;}});return n;})()
    """
    private let chromeResumeJS = """
    (function(){var n=0;document.querySelectorAll('[data-hush]').forEach(function(m){var mode=m.dataset.hush;delete m.dataset.hush;if(mode==='mute'){m.muted=false;}else{try{var p=m.play();if(p&&p.catch)p.catch(function(){});}catch(e){}}n++;});return n;})()
    """
    private let mediaHosts = [
        "youtube.com", "youtu.be", "twitch.tv", "spotify.com",
        "soundcloud.com", "vimeo.com", "netflix.com", "podcasts.apple.com",
        "bandcamp.com", "mixcloud.com"
    ]

    private var sleepyTabs: [String: Date] = [:]     // tab ID -> last timeout
    private var lastMediaTabs: [String] = []         // tab IDs that held media last time (fast path!)
    private var hushedTabs: [String] = []            // tab IDs paused during current dictation
    private var hushedLabels: [String] = []          // human-readable labels for status line
    private var pausedApps: [String] = []            // native players paused ("Music", "Spotify")
    var lastChromeJSError: Bool = false

    init(logger: HushLogger) {
        self.logger = logger
    }

    @discardableResult
    private func osa(_ source: String) -> (output: String?, error: String?) {
        var err: NSDictionary?
        let out = NSAppleScript(source: source)?.executeAndReturnError(&err)
        if let e = err {
            let msg = (e[NSAppleScript.errorMessage] as? String) ?? "\(e)"
            logger.log("applescript: \(msg)")
            return (nil, msg)
        }
        return (out?.stringValue, nil)
    }

    private func isRunning(_ appName: String) -> Bool {
        // Fast check via NSWorkspace before spawning an Apple Event
        NSWorkspace.shared.runningApplications.contains {
            $0.localizedName == appName || $0.bundleURL?.deletingPathExtension().lastPathComponent == appName
        }
    }

    private func friendlyLabel(url: String, title: String) -> String {
        let lower = url.lowercased()
        if lower.contains("music.youtube.com") { return "YouTube Music" }
        if lower.contains("youtube.com") || lower.contains("youtu.be") { return "YouTube" }
        if lower.contains("spotify.com") { return "Spotify" }
        if lower.contains("soundcloud.com") { return "SoundCloud" }
        if lower.contains("twitch.tv") { return "Twitch" }
        if lower.contains("vimeo.com") { return "Vimeo" }
        if lower.contains("netflix.com") { return "Netflix" }
        if lower.contains("podcasts.apple.com") { return "Podcasts" }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed.count > 22 ? String(trimmed.prefix(21)) + "…" : trimmed
        }
        return "Chrome"
    }

    private func regularChromeProcesses() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications
            .filter { $0.bundleIdentifier == "com.google.Chrome" && $0.activationPolicy == .regular }
            .sorted { ($0.launchDate ?? .distantFuture) < ($1.launchDate ?? .distantFuture) }
    }

    private func chromeTabKey(pid: pid_t, rawID: Any?) -> String? {
        guard let rawID else { return nil }
        let s = "\(rawID)".trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s != "<null>" else { return nil }
        return "\(pid):\(s)"
    }

    private func numericHitCount(_ result: Any?) -> Int {
        if let n = result as? NSNumber { return n.intValue }
        if let i = result as? Int { return i }
        if let d = result as? Double { return Int(d) }
        if let s = result as? String, let i = Int(s) { return i }
        return 0
    }

    private func inspectSBError(_ err: NSError, tabKey: String?) {
        if err.code == -1712 {
            if let tabKey { sleepyTabs[tabKey] = Date() }
            return
        }
        let info = "\(err.localizedDescription) \(err.userInfo)"
        if info.contains("JavaScript through AppleScript") || info.contains("Allow JavaScript") {
            lastChromeJSError = true
        } else if err.code == -1743 {
            logger.log("chrome automation denied (-1743): \(err.localizedDescription)")
        } else {
            logger.log("chrome sb error (\(err.code)): \(err.localizedDescription)")
        }
    }

    /// Runs JS in real GUI Chrome tabs via PID-targeted ScriptingBridge (immune to headless/QA Chrome processes).
    /// - `only`: if non-nil, only runs in tabs whose `"<pid>:<tabID>"` key is in `only`.
    /// - `activeOnly`: if true (and `only == nil`), only checks the active tab of each window.
    /// - `extraSkip`: additional tab keys already checked in an earlier stage.
    private func chromeRun(
        _ js: String,
        only: [String]? = nil,
        activeOnly: Bool = false,
        extraSkip: [String] = []
    ) -> (hits: [ChromeHit], checked: [String]) {
        let chromes = regularChromeProcesses()
        guard !chromes.isEmpty else { return ([], []) }

        let now = Date()
        sleepyTabs = sleepyTabs.filter { now.timeIntervalSince($0.value) < 1800 }
        let onlySet = only.map(Set.init)
        let skipSet = only == nil ? Set(Array(sleepyTabs.keys) + extraSkip) : Set<String>()

        var hits: [ChromeHit] = []
        var checked: [String] = []
        var sawJSError = false

        for app in chromes {
            let pid = app.processIdentifier
            if let onlySet, !onlySet.contains(where: { $0.hasPrefix("\(pid):") }) {
                continue
            }
            guard let sb = SBApplication(processIdentifier: pid) else { continue }
            let errDelegate = ChromeSBErrorDelegate()
            sb.delegate = errDelegate
            sb.timeout = 60 // 1 second (1/60s ticks)

            let chrome = unsafeBitCast(sb, to: SBChromeApplication.self)
            guard let windows = chrome.windows else { continue }

            for w in windows {
                let win = unsafeBitCast(w as AnyObject, to: SBChromeWindow.self)

                if activeOnly && onlySet == nil {
                    guard let tab = win.activeTab,
                          let key = chromeTabKey(pid: pid, rawID: tab.id),
                          !skipSet.contains(key) else { continue }
                    checked.append(key)
                    errDelegate.lastError = nil
                    let res = tab.executeJavascript?(js)
                    if let err = errDelegate.lastError {
                        inspectSBError(err, tabKey: key)
                        if lastChromeJSError { sawJSError = true }
                    } else if numericHitCount(res) > 0 {
                        sleepyTabs.removeValue(forKey: key)
                        let url = tab.URL ?? ""
                        let title = tab.title ?? ""
                        hits.append(ChromeHit(tabID: key, label: friendlyLabel(url: url, title: title)))
                    }
                    continue
                }

                guard let tabs = win.tabs else { continue }
                let rawIDs = tabs.array(byApplying: NSSelectorFromString("id"))
                let count = min(tabs.count, rawIDs.count)
                for i in 0..<count {
                    guard let key = chromeTabKey(pid: pid, rawID: rawIDs[i]) else { continue }
                    if let onlySet, !onlySet.contains(key) { continue }
                    if skipSet.contains(key) { continue }

                    let tab = unsafeBitCast(tabs.object(at: i) as AnyObject, to: SBChromeTab.self)
                    checked.append(key)
                    errDelegate.lastError = nil
                    let res = tab.executeJavascript?(js)
                    if let err = errDelegate.lastError {
                        inspectSBError(err, tabKey: key)
                        if lastChromeJSError { sawJSError = true }
                    } else if numericHitCount(res) > 0 {
                        sleepyTabs.removeValue(forKey: key)
                        let url = tab.URL ?? ""
                        let title = tab.title ?? ""
                        hits.append(ChromeHit(tabID: key, label: friendlyLabel(url: url, title: title)))
                    }
                }
            }
        }

        lastChromeJSError = sawJSError
        return (hits, checked)
    }

    /// Fast batch metadata read (~20 ms, never wakes sleeping tabs) across real GUI Chrome instances.
    private func chromePriorityTabIDs() -> [String] {
        let chromes = regularChromeProcesses()
        guard !chromes.isEmpty else { return [] }

        let now = Date()
        sleepyTabs = sleepyTabs.filter { now.timeIntervalSince($0.value) < 1800 }

        var ordered: [String] = []
        var seen = Set<String>()
        func add(_ key: String) {
            if !key.isEmpty, seen.insert(key).inserted { ordered.append(key) }
        }
        for key in lastMediaTabs { add(key) }

        for app in chromes {
            let pid = app.processIdentifier
            guard let sb = SBApplication(processIdentifier: pid) else { continue }
            let errDelegate = ChromeSBErrorDelegate()
            sb.delegate = errDelegate
            sb.timeout = 60

            let chrome = unsafeBitCast(sb, to: SBChromeApplication.self)
            guard let windows = chrome.windows else { continue }

            for w in windows {
                let win = unsafeBitCast(w as AnyObject, to: SBChromeWindow.self)
                if let active = win.activeTab, let activeKey = chromeTabKey(pid: pid, rawID: active.id) {
                    add(activeKey)
                }
                guard let tabs = win.tabs else { continue }
                let rawIDs = tabs.array(byApplying: NSSelectorFromString("id"))
                let rawURLs = (tabs.array(byApplying: NSSelectorFromString("URL")) as? [String]) ?? []
                let count = min(rawIDs.count, rawURLs.count)
                for i in 0..<count {
                    guard let key = chromeTabKey(pid: pid, rawID: rawIDs[i]) else { continue }
                    let url = rawURLs[i].lowercased()
                    if sleepyTabs[key] == nil && mediaHosts.contains(where: { url.contains($0) }) {
                        add(key)
                    }
                }
            }
        }
        return ordered
    }

    /// Stage 1: pause last-known media tabs + active tabs + media-domain Chrome tabs (YouTube/Twitch/etc.) immediately.
    /// Returns checked Chrome tab IDs so Stage 2 can sweep only the remaining tabs.
    func pauseFast(
        chrome: Bool,
        music: Bool,
        spotify: Bool,
        onSummaryUpdate: @escaping ([String], Bool) -> Void
    ) -> [String] {
        hushedTabs = []
        hushedLabels = []
        pausedApps = []

        var checkedChrome: [String] = []
        let t0 = Date()

        if chrome && isRunning("Google Chrome") {
            let priority = chromePriorityTabIDs()
            let res: (hits: [ChromeHit], checked: [String])
            if !priority.isEmpty {
                res = chromeRun(chromePauseJS, only: priority)
            } else {
                res = chromeRun(chromePauseJS, activeOnly: true)
            }
            checkedChrome = res.checked
            if !res.hits.isEmpty {
                let ids = res.hits.map(\.tabID)
                hushedTabs.append(contentsOf: ids)
                hushedLabels.append(contentsOf: res.hits.map(\.label))
                lastMediaTabs = ids
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                logger.log("paused media in \(ids.count) Chrome tab(s) (fast path: \(ms) ms)")
            }
        }

        let nativeTargets: [(String, Bool)] = [("Music", music), ("Spotify", spotify)]
        for (app, enabled) in nativeTargets where enabled && isRunning(app) {
            if osa("tell application \"\(app)\" to return (player state as string)").output == "playing" {
                osa("tell application \"\(app)\" to pause")
                pausedApps.append(app)
                hushedLabels.append(app)
                logger.log("paused \(app)")
            }
        }

        onSummaryUpdate(hushedLabels, lastChromeJSError)
        return checkedChrome
    }

    /// Stage 2: sweep remaining awake Chrome tabs in case another tab started playing.
    func pauseSweepRemaining(
        alreadyChecked: [String],
        onSummaryUpdate: @escaping ([String], Bool) -> Void
    ) {
        guard isRunning("Google Chrome") else { return }
        let res = chromeRun(chromePauseJS, only: nil, activeOnly: false, extraSkip: alreadyChecked)
        if !res.hits.isEmpty {
            let newIDs = res.hits.map(\.tabID).filter { !hushedTabs.contains($0) }
            if !newIDs.isEmpty {
                hushedTabs.append(contentsOf: newIDs)
                for hit in res.hits where newIDs.contains(hit.tabID) {
                    hushedLabels.append(hit.label)
                }
                lastMediaTabs = hushedTabs
                logger.log("paused media in \(newIDs.count) additional Chrome tab(s) (sweep)")
                onSummaryUpdate(hushedLabels, lastChromeJSError)
            }
        }
    }

    func resumeAll() {
        let t0 = Date()
        if !hushedTabs.isEmpty {
            let res = chromeRun(chromeResumeJS, only: hushedTabs)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            logger.log("resumed media in \(res.hits.count) Chrome tab(s) (\(ms) ms)")
        }
        for app in pausedApps {
            osa("tell application \"\(app)\" to play")
            logger.log("resumed \(app)")
        }
        hushedTabs = []
        hushedLabels = []
        pausedApps = []
    }

    func clearSession() {
        hushedTabs = []
        hushedLabels = []
        pausedApps = []
    }
}

// MARK: - Main observable state for SwiftUI

@MainActor
public final class HushEngine: ObservableObject {
    private enum Keys {
        static let isEnabled = "hush.isEnabled"
        static let watchedApps = "hush.watchedApps"
        static let seenKnownIDs = "hush.seenKnownIDs"
        static let pauseChrome = "hush.pauseChrome"
        static let pauseMusic = "hush.pauseMusic"
        static let pauseSpotify = "hush.pauseSpotify"
    }

    @Published public var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Keys.isEnabled)
            if !isEnabled && isHushing {
                stopHushingNow()
            }
            updateStatusText()
        }
    }

    @Published public var watchedApps: [WatchedApp] {
        didSet {
            saveWatchedApps()
            updateStatusText()
        }
    }

    @Published public var pauseChrome: Bool {
        didSet { UserDefaults.standard.set(pauseChrome, forKey: Keys.pauseChrome) }
    }

    @Published public var pauseMusic: Bool {
        didSet { UserDefaults.standard.set(pauseMusic, forKey: Keys.pauseMusic) }
    }

    @Published public var pauseSpotify: Bool {
        didSet { UserDefaults.standard.set(pauseSpotify, forKey: Keys.pauseSpotify) }
    }

    @Published public var isHushing: Bool = false
    @Published public var statusText: String = ""
    @Published public var chromeNeedsJSEnable: Bool = false
    @Published public var launchAtLogin: Bool = false
    @Published public var launchAtLoginHint: String? = nil

    private let logger = HushLogger()
    private let media: MediaController
    private let engineQueue = DispatchQueue(label: "dev.jjux.hush.engine", qos: .userInitiated)
    private var pollTimer: Timer?

    private let grace: TimeInterval = 1.2
    private var lastUsers: [String] = []
    private var releasedAt: Date?
    private var isAsleep: Bool = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private var activeAgentName: String?
    private var pausedLabels: [String] = []
    private var sessionToken: UInt64 = 0
    private let activeToken = TokenBox()

    public init() {
        let ud = UserDefaults.standard
        self.media = MediaController(logger: logger)

        self.isEnabled = ud.object(forKey: Keys.isEnabled) == nil ? true : ud.bool(forKey: Keys.isEnabled)
        self.pauseChrome = ud.object(forKey: Keys.pauseChrome) == nil ? true : ud.bool(forKey: Keys.pauseChrome)
        self.pauseMusic = ud.object(forKey: Keys.pauseMusic) == nil ? true : ud.bool(forKey: Keys.pauseMusic)
        self.pauseSpotify = ud.object(forKey: Keys.pauseSpotify) == nil ? true : ud.bool(forKey: Keys.pauseSpotify)

        let discovered = KnownAgentDiscovery.discoverInstalled()
        if let data = ud.data(forKey: Keys.watchedApps),
           var decoded = try? JSONDecoder().decode([WatchedApp].self, from: data) {
            var seen = Set(ud.stringArray(forKey: Keys.seenKnownIDs) ?? decoded.map(\.id))
            var changed = false
            for app in discovered where !seen.contains(app.id) {
                seen.insert(app.id)
                if !decoded.contains(where: { $0.id == app.id }) {
                    decoded.append(app)
                    changed = true
                }
            }
            self.watchedApps = decoded
            ud.set(Array(seen), forKey: Keys.seenKnownIDs)
            if changed, let updated = try? JSONEncoder().encode(decoded) {
                ud.set(updated, forKey: Keys.watchedApps)
            }
        } else {
            self.watchedApps = discovered
            ud.set(discovered.map(\.id), forKey: Keys.seenKnownIDs)
            if let data = try? JSONEncoder().encode(discovered) {
                ud.set(data, forKey: Keys.watchedApps)
            }
        }

        self.launchAtLogin = SMAppService.mainApp.status == .enabled
        self.updateStatusText()
        self.start()
    }

    public func start() {
        let names = watchedApps.filter(\.enabled).map(\.id).joined(separator: ", ")
        logger.log("hush app started; triggers: \(names); grace \(grace)s")

        registerSleepWakeObservers()
        startPollTimer()
    }

    public func shutdown() {
        pollTimer?.invalidate()
        pollTimer = nil
        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        if isHushing {
            let sem = DispatchSemaphore(value: 0)
            engineQueue.async { [media] in
                media.resumeAll()
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 2.0)
        }
    }

    private func startPollTimer() {
        pollTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.pollTimer = timer
    }

    private func registerSleepWakeObservers() {
        guard workspaceObservers.isEmpty else { return }
        let nc = NSWorkspace.shared.notificationCenter
        let sleepObs = nc.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemSleep()
            }
        }
        let wakeObs = nc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemWake()
            }
        }
        workspaceObservers = [sleepObs, wakeObs]
    }

    private func handleSystemSleep() {
        guard !isAsleep else { return }
        isAsleep = true
        pollTimer?.invalidate()
        pollTimer = nil
        if isHushing {
            sessionToken &+= 1
            activeToken.set(0)
            isHushing = false
            releasedAt = nil
            activeAgentName = nil
            pausedLabels = []
            updateStatusText()
            engineQueue.async { [media] in
                media.clearSession()
            }
        }
        logger.log("system sleeping; paused polling")
    }

    private func handleSystemWake() {
        guard isAsleep else { return }
        isAsleep = false
        lastUsers = []
        releasedAt = nil
        startPollTimer()
        logger.log("system woke; resumed polling")
    }

    public func addApp(from url: URL) {
        guard let app = KnownAgentDiscovery.appFromBundleURL(url) else { return }
        if let idx = watchedApps.firstIndex(where: { $0.id == app.id }) {
            watchedApps[idx].enabled = true
            watchedApps[idx].appPath = app.appPath
        } else {
            watchedApps.append(app)
        }
    }

    public func removeApp(id: String) {
        watchedApps.removeAll { $0.id == id }
    }

    public func toggleApp(id: String, enabled: Bool) {
        guard let idx = watchedApps.firstIndex(where: { $0.id == id }) else { return }
        watchedApps[idx].enabled = enabled
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginHint = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = SMAppService.mainApp.status == .enabled
            if enabled && SMAppService.mainApp.status == .requiresApproval {
                launchAtLoginHint = "Approve Hush in System Settings › General › Login Items."
            }
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            launchAtLoginHint = "Move Hush to Applications to enable login start."
            logger.log("login item error: \(error.localizedDescription)")
        }
    }

    public func refreshLoginItemStatus() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private func saveWatchedApps() {
        if let data = try? JSONEncoder().encode(watchedApps) {
            UserDefaults.standard.set(data, forKey: Keys.watchedApps)
        }
    }

    private func matchingApp(for micUsers: [String]) -> (app: WatchedApp, micBundle: String)? {
        let enabledApps = watchedApps.filter(\.enabled)
        for user in micUsers {
            if let app = enabledApps.first(where: { $0.matches(micBundleID: user) }) {
                return (app, user)
            }
        }
        return nil
    }

    private func tick() {
        guard isEnabled, !isAsleep else { return }

        let users = MicProbe.activeMicBundleIDs()
        if users != lastUsers {
            logger.log("mic users: \(users)")
            lastUsers = users
        }

        if let match = matchingApp(for: users) {
            releasedAt = nil
            if !isHushing {
                beginHushing(agentName: match.app.name, micBundle: match.micBundle)
            }
        } else if isHushing {
            if releasedAt == nil { releasedAt = Date() }
            if Date().timeIntervalSince(releasedAt!) >= grace {
                endHushing()
            }
        }
    }

    private func beginHushing(agentName: String, micBundle: String) {
        sessionToken &+= 1
        let token = sessionToken
        activeToken.set(token)
        isHushing = true
        activeAgentName = agentName
        pausedLabels = []
        updateStatusText()
        logger.log("dictation started (\(micBundle))")

        let chromeOn = pauseChrome
        let musicOn = pauseMusic
        let spotifyOn = pauseSpotify
        let tokenBox = activeToken

        engineQueue.async { [weak self, media] in
            let checked = media.pauseFast(chrome: chromeOn, music: musicOn, spotify: spotifyOn) { [weak self] labels, jsErr in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionToken == token else { return }
                    self.pausedLabels = labels
                    self.chromeNeedsJSEnable = jsErr
                    self.updateStatusText()
                }
            }

            guard chromeOn, let self else { return }
            // Dispatch Stage 2 separately so an early dictation-end resumes immediately without waiting for full sweep
            self.engineQueue.async { [weak self, media] in
                guard tokenBox.isActive(token) else { return }
                media.pauseSweepRemaining(alreadyChecked: checked) { [weak self] labels, jsErr in
                    Task { @MainActor [weak self] in
                        guard let self, self.sessionToken == token else { return }
                        self.pausedLabels = labels
                        self.chromeNeedsJSEnable = jsErr
                        self.updateStatusText()
                    }
                }
            }
        }
    }

    private func endHushing() {
        sessionToken &+= 1
        activeToken.set(0)
        isHushing = false
        releasedAt = nil
        activeAgentName = nil
        pausedLabels = []
        updateStatusText()
        logger.log("dictation ended")

        engineQueue.async { [media] in
            media.resumeAll()
        }
    }

    private func stopHushingNow() {
        sessionToken &+= 1
        activeToken.set(0)
        isHushing = false
        releasedAt = nil
        activeAgentName = nil
        pausedLabels = []
        updateStatusText()
        logger.log("hush toggled off; resuming paused media")

        engineQueue.async { [media] in
            media.resumeAll()
        }
    }

    private func updateStatusText() {
        if !isEnabled {
            statusText = "Off"
            return
        }
        if isHushing {
            let who = activeAgentName ?? "an app"
            if pausedLabels.isEmpty {
                statusText = "\(who) is listening"
            } else {
                let unique = Array(NSOrderedSet(array: pausedLabels)) as? [String] ?? pausedLabels
                let summary: String
                if unique.count == 1 {
                    summary = unique[0]
                } else if unique.count == 2 {
                    summary = "\(unique[0]) and \(unique[1])"
                } else {
                    summary = "\(unique[0]) +\(unique.count - 1)"
                }
                statusText = "Paused \(summary) while \(who) listens"
            }
            return
        }

        let count = watchedApps.filter(\.enabled).count
        if count == 0 {
            statusText = "No apps selected"
        } else if count == 1 {
            statusText = "Listening for 1 app"
        } else {
            statusText = "Listening for \(count) apps"
        }
    }
}
