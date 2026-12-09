import AppKit
import Foundation

public struct WatchedApp: Identifiable, Codable, Equatable, Hashable {
    public var id: String          // bundle ID (matched by exact or prefix + ".")
    public var name: String
    public var enabled: Bool
    public var appPath: String?

    public init(id: String, name: String, enabled: Bool = true, appPath: String? = nil) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.appPath = appPath
    }

    public func matches(micBundleID: String) -> Bool {
        micBundleID == id || micBundleID.hasPrefix(id + ".")
    }

    public func resolvedURL() -> URL? {
        if let appPath, FileManager.default.fileExists(atPath: appPath) {
            return URL(fileURLWithPath: appPath)
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
    }

    public func icon() -> NSImage {
        let img: NSImage
        if let url = resolvedURL() {
            img = NSWorkspace.shared.icon(forFile: url.path)
        } else {
            img = NSImage(systemSymbolName: "app", accessibilityDescription: name) ?? NSImage()
        }
        img.size = NSSize(width: 16, height: 16)
        return img
    }
}

public enum KnownAgentDiscovery {
    private struct Rule {
        let priority: Int
        let match: (_ bundleID: String, _ appName: String) -> Bool
    }

    private static let rules: [Rule] = [
        Rule(priority: 10) { id, _ in id == "com.anthropic.claudefordesktop" },
        Rule(priority: 20) { id, _ in id.hasPrefix("com.openai.") },
        Rule(priority: 30) { id, _ in id.hasPrefix("com.google.Gemini") },
        Rule(priority: 40) { id, _ in id == "com.google.antigravity" || id.hasPrefix("com.google.antigravity-") },
        Rule(priority: 50) { id, name in
            id == "com.todesktop.230313mzl4w4u92"
                || id.hasPrefix("com.anysphere.")
                || id.lowercased().contains("cursor")
                || name.localizedCaseInsensitiveContains("cursor")
        },
        Rule(priority: 55) { id, _ in id == "com.nousresearch.hermes" },
        Rule(priority: 60) { id, _ in id == "com.google.Chrome" }
    ]

    /// Scans /Applications and ~/Applications for known agent apps on first launch.
    public static func discoverInstalled() -> [WatchedApp] {
        let fm = FileManager.default
        let searchDirs = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ]

        var found: [(priority: Int, app: WatchedApp)] = []
        var seenIDs: Set<String> = []

        for dir in searchDirs {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for url in items where url.pathExtension.lowercased() == "app" {
                guard let bundle = Bundle(url: url),
                      let bundleID = bundle.bundleIdentifier,
                      !bundleID.isEmpty,
                      !seenIDs.contains(bundleID) else { continue }

                let displayName = cleanDisplayName(for: bundle, url: url)
                guard let rule = rules.first(where: { $0.match(bundleID, displayName) }) else { continue }

                seenIDs.insert(bundleID)
                found.append((
                    rule.priority,
                    WatchedApp(id: bundleID, name: displayName, enabled: true, appPath: url.path)
                ))
            }
        }

        // Fallback if none were found in /Applications (e.g. fresh Mac)
        if found.isEmpty {
            return [
                WatchedApp(id: "com.anthropic.claudefordesktop", name: "Claude", enabled: true),
                WatchedApp(id: "com.openai.chat", name: "ChatGPT", enabled: true),
                WatchedApp(id: "com.google.Chrome", name: "Google Chrome", enabled: true)
            ]
        }

        return found
            .sorted { a, b in
                if a.priority != b.priority { return a.priority < b.priority }
                return a.app.name.localizedCaseInsensitiveCompare(b.app.name) == .orderedAscending
            }
            .map(\.app)
    }

    public static func appFromBundleURL(_ url: URL) -> WatchedApp? {
        guard let bundle = Bundle(url: url),
              let bundleID = bundle.bundleIdentifier,
              !bundleID.isEmpty else { return nil }
        return WatchedApp(
            id: bundleID,
            name: cleanDisplayName(for: bundle, url: url),
            enabled: true,
            appPath: url.path
        )
    }

    private static func cleanDisplayName(for bundle: Bundle, url: URL) -> String {
        if let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, !name.isEmpty {
            return name
        }
        if let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String, !name.isEmpty {
            return name
        }
        return url.deletingPathExtension().lastPathComponent
    }
}
