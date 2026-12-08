// hush: pause what's playing while you dictate to an agent, resume when you stop.
//
// How it works: macOS (14.2+) lists which apps are using audio input. When one of the
// "trigger" apps (Chrome, Gemini, Antigravity…) starts using the microphone, hush pauses
// media that is playing (Chrome tabs, Music, Spotify) and remembers exactly what it paused.
// When the trigger app lets go of the mic, hush waits a moment and resumes only those.
//
// usage: hush [-v] [--trigger <bundle id prefix>]... [--grace <seconds>]
// MIT License. Menu bar version coming.

import CoreAudio
import Foundation

// ---------------------------------------------------------------- options
var verbose = false
var triggers: [String] = []
var grace: TimeInterval = 1.2          // wait this long after the mic is released before resuming
var args = CommandLine.arguments.dropFirst().makeIterator()
while let a = args.next() {
    switch a {
    case "-v", "--verbose": verbose = true
    case "--trigger": if let t = args.next() { triggers.append(t) }
    case "--grace": if let g = args.next(), let s = Double(g) { grace = s }
    case "-h", "--help":
        print("hush [-v] [--trigger <bundle id prefix>]... [--grace <seconds>]")
        print("Pauses Chrome tabs, Music and Spotify while a trigger app uses the microphone.")
        exit(0)
    default: FileHandle.standardError.write("unknown option \(a)\n".data(using: .utf8)!); exit(2)
    }
}
if triggers.isEmpty { triggers = ["com.google.Chrome", "com.openai.chat", "com.anthropic.claudefordesktop"] }

func log(_ s: String) {
    guard verbose else { return }
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
    print("[\(f.string(from: Date()))] \(s)"); fflush(stdout)
}

// ---------------------------------------------------------------- who is using the mic
func property<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ initial: T) -> T? {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var value = initial; var size = UInt32(MemoryLayout<T>.size)
    let err = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0) }
    return err == noErr ? value : nil
}

func micUsers() -> [String] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
    var users: [String] = []
    for id in ids {
        guard let running: UInt32 = property(id, kAudioProcessPropertyIsRunningInput, UInt32(0)), running != 0 else { continue }
        if let cf: CFString = property(id, kAudioProcessPropertyBundleID, "" as CFString) {
            let s = cf as String
            if !s.isEmpty { users.append(s) }
        }
    }
    return users.sorted()
}

func isTrigger(_ bundle: String) -> Bool { triggers.contains { bundle.hasPrefix($0) } }

// ---------------------------------------------------------------- pausing and resuming
@discardableResult
func osa(_ source: String) -> String? {
    var err: NSDictionary?
    let out = NSAppleScript(source: source)?.executeAndReturnError(&err)
    if let e = err { log("applescript: \(e[NSAppleScript.errorMessage] ?? e)") ; return nil }
    return out?.stringValue
}

func isRunning(_ app: String) -> Bool {
    osa("application \"\(app)\" is running") == "true"
}

// Chrome: pause every playing <video>/<audio> and tag it so we resume exactly those.
// Needs Chrome › View › Developer › "Allow JavaScript from Apple Events".
// Sleeping or busy tabs can stall a script call for minutes, so each tab gets 1 second.
let chromePause = """
(function(){var n=0;document.querySelectorAll('video,audio').forEach(function(m){if(!m.paused&&!m.ended){m.pause();m.dataset.hush='1';n++;}});return n;})()
"""
let chromeResume = """
(function(){var n=0;document.querySelectorAll('[data-hush]').forEach(function(m){delete m.dataset.hush;m.play();n++;});return n;})()
"""
func chromeRun(_ js: String) -> Int {
    guard isRunning("Google Chrome") else { return 0 }
    let escaped = js.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    let script = """
    set total to 0
    tell application "Google Chrome"
        repeat with w in windows
            repeat with t in tabs of w
                try
                    with timeout of 1 seconds
                        set total to total + (execute t javascript "\(escaped)")
                    end timeout
                end try
            end repeat
        end repeat
    end tell
    return total
    """
    return Int(osa(script) ?? "0") ?? 0
}

var pausedApps: [String] = []     // native players we paused (Music, Spotify)
var pausedChrome = 0

func pauseAll() {
    pausedChrome = chromeRun(chromePause)
    if pausedChrome > 0 { log("paused \(pausedChrome) media element(s) in Google Chrome") }
    for app in ["Music", "Spotify"] where isRunning(app) {
        if osa("tell application \"\(app)\" to return (player state as string)") == "playing" {
            osa("tell application \"\(app)\" to pause"); pausedApps.append(app); log("paused \(app)")
        }
    }
}

func resumeAll() {
    if pausedChrome > 0 { let n = chromeRun(chromeResume); log("resumed \(n) media element(s) in Google Chrome") }
    for app in pausedApps { osa("tell application \"\(app)\" to play"); log("resumed \(app)") }
    pausedChrome = 0; pausedApps = []
}

// ---------------------------------------------------------------- main loop (4 checks a second)
log("hush started; triggers: \(triggers.joined(separator: ", ")); grace \(grace)s")
var lastUsers: [String] = []
var dictating = false
var releasedAt: Date?

let timer = Timer(timeInterval: 0.25, repeats: true) { _ in
    let users = micUsers()
    if users != lastUsers { log("mic users: \(users)"); lastUsers = users }
    let triggered = users.first(where: isTrigger)
    if let who = triggered {
        releasedAt = nil
        if !dictating { dictating = true; log("dictation started (\(who))"); pauseAll() }
    } else if dictating {
        if releasedAt == nil { releasedAt = Date() }
        if Date().timeIntervalSince(releasedAt!) >= grace { dictating = false; releasedAt = nil; log("dictation ended"); resumeAll() }
    }
}
RunLoop.main.add(timer, forMode: .common)
signal(SIGTERM) { _ in exit(0) }
RunLoop.main.run()
