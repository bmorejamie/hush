import AppKit
import CoreAudio
import Foundation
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

    private func asList(_ ids: [String]) -> String {
        "{" + ids.map { "\"\($0)\"" }.joined(separator: ",") + "}"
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

    /// Runs JS in Chrome tabs using batch `id of every tab of w` for low IPC overhead.
    /// - `only`: if non-nil, only runs in tabs whose ID is in `only`.
    /// - `activeOnly`: if true (and `only == nil`), only checks the active tab of each window.
    /// - `extraSkip`: additional tab IDs already checked in an earlier stage.
    private func chromeRun(
        _ js: String,
        only: [String]? = nil,
        activeOnly: Bool = false,
        extraSkip: [String] = []
    ) -> (hits: [ChromeHit], checked: [String]) {
        guard isRunning("Google Chrome") else { return ([], []) }

        let now = Date()
        sleepyTabs = sleepyTabs.filter { now.timeIntervalSince($0.value) < 1800 }
        let skip = only == nil ? Array(Set(Array(sleepyTabs.keys) + extraSkip)) : []
        let escaped = js
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")

        let script: String
        if activeOnly && only == nil {
            script = """
            set skipIds to \(asList(skip))
            set hits to ""
            set slow to ""
            set checked to ""
            set jsErr to ""
            tell application "Google Chrome"
                repeat with w in windows
                    try
                        set t to active tab of w
                        set tid to (id of t) as string
                        if skipIds does not contain tid then
                            set checked to checked & tid & ","
                            try
                                with timeout of 1 seconds
                                    if (execute t javascript "\(escaped)") > 0 then
                                        set u to URL of t
                                        set ttl to title of t
                                        set hits to hits & tid & "\u{1F}" & u & "\u{1F}" & ttl & "\u{1E}"
                                    end if
                                end timeout
                            on error errMsg number n
                                if n is -1712 then
                                    set slow to slow & tid & ","
                                else if errMsg contains "JavaScript through AppleScript" or errMsg contains "Allow JavaScript" then
                                    set jsErr to "JS_DISABLED"
                                end if
                            end try
                        end if
                    end try
                end repeat
            end tell
            return hits & "\u{1D}" & slow & "\u{1D}" & checked & "\u{1D}" & jsErr
            """
        } else {
            script = """
            set onlyIds to \(asList(only ?? []))
            set skipIds to \(asList(skip))
            set hits to ""
            set slow to ""
            set checked to ""
            set jsErr to ""
            tell application "Google Chrome"
                repeat with w in windows
                    try
                        set tList to every tab of w
                        set idList to id of every tab of w
                        repeat with i from 1 to count of idList
                            set tid to (item i of idList) as string
                            if (onlyIds is {} or onlyIds contains tid) and skipIds does not contain tid then
                                set t to item i of tList
                                set checked to checked & tid & ","
                                try
                                    with timeout of 1 seconds
                                        if (execute t javascript "\(escaped)") > 0 then
                                            set u to URL of t
                                            set ttl to title of t
                                            set hits to hits & tid & "\u{1F}" & u & "\u{1F}" & ttl & "\u{1E}"
                                        end if
                                    end timeout
                                on error errMsg number n
                                    if n is -1712 then
                                        set slow to slow & tid & ","
                                    else if errMsg contains "JavaScript through AppleScript" or errMsg contains "Allow JavaScript" then
                                        set jsErr to "JS_DISABLED"
                                    end if
                                end try
                            end if
                        end repeat
                    end try
                end repeat
            end tell
            return hits & "\u{1D}" & slow & "\u{1D}" & checked & "\u{1D}" & jsErr
            """
        }

        let (raw, _) = osa(script)
        guard let raw else { return ([], []) }
        let sections = raw.components(separatedBy: "\u{1D}")

        let hitRecords = (sections.count > 0 ? sections[0] : "")
            .split(separator: "\u{1E}")
            .compactMap { rec -> ChromeHit? in
                let cols = rec.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
                guard let tid = cols.first, !tid.isEmpty else { return nil }
                let url = cols.count > 1 ? cols[1] : ""
                let ttl = cols.count > 2 ? cols[2] : ""
                return ChromeHit(tabID: tid, label: friendlyLabel(url: url, title: ttl))
            }

        let slowIDs = (sections.count > 1 ? sections[1] : "").split(separator: ",").map(String.init)
        for tid in slowIDs { sleepyTabs[tid] = Date() }
        for hit in hitRecords { sleepyTabs.removeValue(forKey: hit.tabID) }

        let checkedIDs = (sections.count > 2 ? sections[2] : "").split(separator: ",").map(String.init)
        let jsFlag = sections.count > 3 ? sections[3] : ""
        lastChromeJSError = (jsFlag == "JS_DISABLED")

        return (hitRecords, checkedIDs)
    }

    /// Fast batch metadata read (~25 ms, never wakes sleeping tabs) to find active tabs + media-domain tabs.
    private func chromePriorityTabIDs() -> [String] {
        guard isRunning("Google Chrome") else { return [] }
        let script = """
        set out to ""
        tell application "Google Chrome"
            repeat with w in windows
                try
                    set actId to (id of active tab of w) as string
                    set out to out & actId & "\u{1F}ACTIVE\u{1E}"
                    set idList to id of every tab of w
                    set urlList to URL of every tab of w
                    repeat with i from 1 to count of idList
                        set tid to (item i of idList) as string
                        set u to (item i of urlList) as string
                        set out to out & tid & "\u{1F}" & u & "\u{1E}"
                    end repeat
                end try
            end repeat
        end tell
        return out
        """
        guard let raw = osa(script).output else { return [] }
        let now = Date()
        sleepyTabs = sleepyTabs.filter { now.timeIntervalSince($0.value) < 1800 }
        var ordered: [String] = []
        var seen = Set<String>()
        func add(_ id: String) {
            if !id.isEmpty, seen.insert(id).inserted { ordered.append(id) }
        }
        for id in lastMediaTabs { add(id) }
        for rec in raw.split(separator: "\u{1E}") {
            let cols = rec.split(separator: "\u{1F}", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard cols.count == 2 else { continue }
            let tid = cols[0], val = cols[1].lowercased()
            if val == "active" {
                add(tid)
            } else if sleepyTabs[tid] == nil && mediaHosts.contains(where: { val.contains($0) }) {
                add(tid)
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
