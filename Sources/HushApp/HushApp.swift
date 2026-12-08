import AppKit
import HushCore
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    var onTerminate: (() -> Void)?

    func applicationWillTerminate(_ notification: Notification) {
        onTerminate?()
    }
}

@main
struct HushApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var engine = HushEngine()

    var body: some Scene {
        MenuBarExtra {
            PopoverView(engine: engine)
                .onAppear {
                    engine.refreshLoginItemStatus()
                    let eng = engine
                    appDelegate.onTerminate = { [weak eng] in
                        Task { @MainActor in
                            eng?.shutdown()
                        }
                    }
                }
        } label: {
            Image(systemName: engine.isHushing ? "speaker.slash.fill" : "speaker.slash")
                .symbolRenderingMode(.monochrome)
                .accessibilityLabel(engine.isHushing ? "Hush (paused media)" : "Hush")
        }
        .menuBarExtraStyle(.window)
    }
}
