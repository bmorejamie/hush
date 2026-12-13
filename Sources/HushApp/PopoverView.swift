import AppKit
import HushCore
import SwiftUI
import UniformTypeIdentifiers

private enum HushTheme {
    // Matches Bass Lab / Capture purple family (#6B4FE0 .. #9A82FF)
    static let accent = Color(red: 0x7C / 255.0, green: 0x5D / 255.0, blue: 0xF0 / 255.0)
    static let accentLight = Color(red: 0x9A / 255.0, green: 0x82 / 255.0, blue: 0xFF / 255.0)
}

private struct HushSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.label
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule(style: .continuous)
                    .fill(configuration.isOn ? HushTheme.accent : Color.primary.opacity(0.14))
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(
                                configuration.isOn ? HushTheme.accentLight.opacity(0.35) : Color.primary.opacity(0.12),
                                lineWidth: 0.5
                            )
                    )
                    .frame(width: 26, height: 15)

                Circle()
                    .fill(Color.white.opacity(configuration.isOn ? 0.98 : 0.78))
                    .shadow(color: Color.black.opacity(0.25), radius: 1, x: 0, y: 0.5)
                    .frame(width: 11, height: 11)
                    .padding(2)
            }
            .animation(.easeInOut(duration: 0.14), value: configuration.isOn)
            .contentShape(Rectangle())
            .onTapGesture {
                configuration.isOn.toggle()
            }
        }
    }
}

@MainActor
final class PopoverUIState: ObservableObject {
    @Published var showChromeHelp: Bool
    @Published var hoveredAppID: String?
    @Published var hoverAddApp = false
    @Published var hoverQuit = false
    @Published var hoverHow = false

    init(showChromeHelp: Bool = false) {
        self.showChromeHelp = showChromeHelp
    }
}

struct PopoverView: View {
    @ObservedObject var engine: HushEngine
    @StateObject private var ui: PopoverUIState

    init(engine: HushEngine, initialShowChromeHelp: Bool = false) {
        self.engine = engine
        self._ui = StateObject(wrappedValue: PopoverUIState(showChromeHelp: initialShowChromeHelp))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
            hairline
            agentsSection
            hairline
            pausesSection
            hairline
            footerSection
        }
        .frame(width: 288)
        .foregroundStyle(.primary)
    }

    // MARK: - Header

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center) {
                Text("Hush")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                Toggle("", isOn: $engine.isEnabled)
                    .labelsHidden()
                    .toggleStyle(HushSwitchStyle())
            }

            HStack(spacing: 6) {
                if engine.isHushing {
                    Circle()
                        .fill(HushTheme.accentLight)
                        .frame(width: 5, height: 5)
                }
                Text(engine.statusText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(engine.isHushing ? .primary : .secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 11)
    }

    // MARK: - Agents

    private var agentsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Agents")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)

            if engine.watchedApps.isEmpty {
                Text("No apps watched yet.")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 4)
            } else {
                let listContent = VStack(spacing: 1) {
                    ForEach(engine.watchedApps) { app in
                        agentRow(app)
                    }
                }
                if engine.watchedApps.count > 14 {
                    ScrollView {
                        listContent
                    }
                    .scrollIndicators(.visible)
                    .frame(maxHeight: 380)
                } else {
                    listContent
                }
            }

            Button(action: pickApp) {
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                        .font(.system(size: 10.5, weight: .medium))
                        .frame(width: 16, alignment: .center)
                    Text("Add app…")
                        .font(.system(size: 12))
                    Spacer()
                }
                .foregroundStyle(ui.hoverAddApp ? .primary : .secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { ui.hoverAddApp = $0 }
        }
        .padding(.vertical, 10)
    }

    private func agentRow(_ app: WatchedApp) -> some View {
        let isHovered = ui.hoveredAppID == app.id
        return HStack(spacing: 8) {
            Image(nsImage: app.icon())
                .interpolation(.high)
                .resizable()
                .frame(width: 16, height: 16)

            Text(app.name)
                .font(.system(size: 12.5))
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(app.enabled ? .primary : .secondary)

            Spacer(minLength: 4)

            if isHovered {
                Button {
                    engine.removeApp(id: app.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Remove \(app.name)")
            }

            Toggle("", isOn: Binding(
                get: { app.enabled },
                set: { engine.toggleApp(id: app.id, enabled: $0) }
            ))
            .labelsHidden()
            .toggleStyle(HushSwitchStyle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(isHovered ? Color.primary.opacity(0.045) : Color.clear)
        .contentShape(Rectangle())
        .onHover { hovering in
            ui.hoveredAppID = hovering ? app.id : (ui.hoveredAppID == app.id ? nil : ui.hoveredAppID)
        }
    }

    // MARK: - Pauses

    private var pausesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Pauses")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 4) {
                sourceRow(title: "Chrome tabs", isOn: $engine.pauseChrome)

                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text("Needs \"Allow JavaScript from Apple Events\"")
                        .font(.system(size: 10.5))
                        .foregroundStyle(engine.chromeNeedsJSEnable ? Color.orange : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button(ui.showChromeHelp ? "Hide" : "How") {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            ui.showChromeHelp.toggle()
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(ui.hoverHow ? .primary : .secondary)
                    .onHover { ui.hoverHow = $0 }
                }

                if ui.showChromeHelp {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("1. In Chrome, open View › Developer.")
                        Text("2. Turn on Allow JavaScript from Apple Events.")
                        Text("3. Click OK when macOS asks Hush to control Chrome.")
                    }
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(0.04))
                    )
                    .padding(.top, 2)
                }
            }

            sourceRow(title: "Music", isOn: $engine.pauseMusic)
            sourceRow(title: "Spotify", isOn: $engine.pauseSpotify)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func sourceRow(title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12.5))
                .foregroundStyle(isOn.wrappedValue ? .primary : .secondary)
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(HushSwitchStyle())
        }
        .padding(.vertical, 1)
    }

    // MARK: - Footer

    private var footerSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Toggle(isOn: Binding(
                    get: { engine.launchAtLogin },
                    set: { engine.setLaunchAtLogin($0) }
                )) {
                    Text("Start at login")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .toggleStyle(HushSwitchStyle())

                Spacer()

                Button("Quit") {
                    engine.shutdown()
                    NSApp.terminate(nil)
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(ui.hoverQuit ? .primary : .secondary)
                .onHover { ui.hoverQuit = $0 }
            }

            if let hint = engine.launchAtLoginHint {
                Text(hint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var hairline: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.09))
            .frame(height: 1)
    }

    // MARK: - App Picker

    private func pickApp() {
        let panel = NSOpenPanel()
        panel.title = "Choose an app to watch"
        panel.prompt = "Add"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true

        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            engine.addApp(from: url)
        }
    }
}
