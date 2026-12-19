import SwiftUI

enum SetupSection: String, CaseIterable, Identifiable {
    case chat = "Chat"
    case workspace = "Workspace"
    case graph = "Graph"
    case widgets = "Widgets"
    case tasks = "Tasks"
    case github = "GitHub"
    case browser = "Browser"
    case terminal = "Manual terminal"
    case projects = "Projects"
    case models = "Models"
    case usage = "Usage"
    case library = "Skills and MCP"
    case mcp = "MCP"
    case skills = "Skills"
    case tools = "Updates & recovery"
    case preferences = "User Preferences"
    case appearance = "Chat appearance"
    case notifications = "Notifications"
    case menuBar = "Menu bar"

    var id: Self { self }
    var label: String { self == .models ? "Models & accounts" : rawValue }
    var isLink: Bool { [.tasks, .github, .browser, .terminal].contains(self) }

    var symbol: String {
        switch self {
        case .chat: "bubble.left"
        case .workspace: "rectangle.3.group"
        case .graph: "atom"
        case .widgets: "square.grid.2x2"
        case .tasks: "checklist"
        case .github: "arrow.triangle.branch"
        case .browser: "globe"
        case .terminal: "terminal"
        case .projects: "folder"
        case .models: "cpu"
        case .usage: "chart.bar"
        case .library: "square.stack.3d.up"
        case .mcp: "powerplug"
        case .skills: "shippingbox"
        case .tools: "arrow.triangle.2.circlepath"
        case .preferences: "person.crop.circle"
        case .appearance: "textformat"
        case .notifications: "bell"
        case .menuBar: "menubar.rectangle"
        }
    }

    static var navigation: [Self] {
        [.chat, .workspace, .graph, .widgets, .tasks, .projects, .github, .browser, .terminal,
         .models, .library, .skills, .mcp, .usage, .preferences, .appearance, .notifications, .menuBar, .tools]
    }
    var identifier: String {
        switch self {
        case .models, .usage, .mcp, .skills, .chat, .graph, .widgets, .github, .tasks, .browser: "settings-" + rawValue.lowercased()
        case .library: "settings-library"
        case .preferences: "settings-user-preferences"
        case .terminal: "settings-terminal"
        default: "settings-" + icon
        }
    }
    /// The bundled SVG is a fallback on systems missing a particular SF Symbol.
    @MainActor @ViewBuilder var artwork: some View {
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            Image(nsImage: image)
        } else {
            AstraIcon(icon)
        }
    }

    var icon: String {
        switch self {
        case .chat: "message-square"
        case .graph: "rotate-3d"
        case .widgets: "layout-grid"
        case .tasks: "list-checks"
        case .github: "git-branch"
        case .browser: "monitor"
        case .terminal: "square-terminal"
        case .workspace: "panels-top-left"
        case .projects: "folders"
        case .models: "coding-agent"
        case .usage: "chart-pie"
        case .library: "layout-grid"
        case .mcp: "network"
        case .skills: "file-code"
        case .tools: "rotate-cw"
        case .preferences: "user"
        case .appearance: "messages-square"
        case .notifications: "bell"
        case .menuBar: "panel-top"
        }
    }
}

struct RuntimeSetup: View {
    let workspace: Workspace
    let restoreStatusItem: () -> String
    @Environment(\.dismiss) private var dismiss
    @State private var section: SetupSection
    @State private var projects: ProjectSettingsModel
    @State private var instructions: PersonalInstructions
    let displayLimit: CGSize?
    @State private var displaySize: CGSize?
    @FocusState private var focusedSection: SetupSection?
    @State private var statusItemResult: String?
    @State private var exportResult: String?
    @State private var advanced = false

    init(workspace: Workspace, restoreStatusItem: @escaping () -> String,
         section: SetupSection = .chat, projects: ProjectSettingsModel? = nil, displayLimit: CGSize? = nil) {
        self.workspace = workspace
        self.restoreStatusItem = restoreStatusItem
        self.displayLimit = displayLimit
        _section = State(initialValue: MacAppUpdateLaunch.reviewAfterLaunch && [.chat, .workspace].contains(section) ? .tools : section)
        _instructions = State(initialValue: PersonalInstructions(host: workspace.host, demo: workspace.demo))
        _projects = State(initialValue: projects ?? ProjectSettingsModel(environment: workspace.settingsEnvironment))
    }

    static let optionsWidth: CGFloat = 980

    static func size(on display: CGSize?, scale: CGFloat) -> CGSize {
        let display = display ?? CGSize(width: 1024, height: 672)
        return CGSize(width: floor(display.width * 0.92 / scale),
                      height: floor(display.height * 0.92 / scale))
    }

    var body: some View {
        let size = Self.size(on: displayLimit ?? displaySize ?? NSScreen.main?.visibleFrame.size,
                             scale: workspace.zoom.scale)
        let compact = size.width < 760
        let inset: CGFloat = compact ? 12 : 24
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: AppBrand.workspaceMark).renderingMode(.template).resizable()
                    .scaledToFit().frame(width: 31, height: 22).accessibilityHidden(true)
                Text("Settings")
                    .font(.system(size: 19, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .medium))
                        .frame(width: 32, height: 32).background(AstraStyle.hover, in: Circle())
                        .contentShape(Circle())
                }
                .keyboardShortcut(.cancelAction).buttonStyle(.plain)
                .disabled(instructions.locked)
                .accessibilityLabel("Done").help("Close settings (Esc)")
            }
            .buttonStyle(AstraButtonStyle())
            .padding(.horizontal, inset)
            .frame(height: compact ? 50 : 60)
            Divider()
            HStack(alignment: .top, spacing: 0) {
                navigation(compact: compact).disabled(instructions.locked)
                Divider()
                page
                    .id(section)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .buttonStyle(AstraButtonStyle())
                    .padding(.horizontal, inset).padding(.vertical, compact ? 10 : 16)
            }
        }
        .font(.system(size: 14))
        .frame(width: size.width, height: size.height)
        .workspaceScale(workspace.zoom.scale)
        .background(SettingsDisplayReader { displaySize = $0 }.allowsHitTesting(false))
        .astraPanel()
        .disabled(workspace.widgets.quitting)
        .interactiveDismissDisabled(instructions.locked || workspace.widgets.quitting)
        .environment(workspace.host)
    }

    @ViewBuilder private var page: some View {
        switch section {
        case .chat:
            options {
                ChatSettings(host: workspace.host, target: workspace.settingsTarget,
                             gitHubConnected: workspace.github.connection != nil, navigate: select)
            }
        case .widgets: options { WidgetSettings(workspace: workspace) }
        case .graph: options { OrbitGraphSettings(workspace: workspace) }
        case .tasks, .github, .browser, .terminal:
            options { Button("Open " + section.label) { select(section) } }
        case .projects:
            ProjectSettings(model: projects, home: workspace.demo ? nil : workspace.home)
                .id(workspace.home)
        case .models: ModelsSettings(workspace: workspace).id(workspace.home)
        case .usage: UsageSettings(workspace: workspace).id(workspace.home)
        case .library: LibrarySettings(workspace: workspace).id(workspace.home)
        case .mcp, .skills:
            VStack(alignment: .leading, spacing: 12) {
                if !workspace.demo {
                    Button { select(.library) } label: {
                        Label("Bring my tools", systemImage: "square.stack.3d.up")
                    }.accessibilityIdentifier("library-open")
                }
                if section == .mcp { MCPSettings(workspace: workspace).id(workspace.home) }
                else { SkillsSettings(workspace: workspace).id(workspace.home) }
            }
        case .workspace:
            options { workspaceOptions }
        case .tools:
            options {
                MacAppUpdateView(workspace: workspace)
                    .onAppear { MacAppUpdateLaunch.reviewAfterLaunch = false }
                UpdateSettings(host: workspace.host)
                LegacySettings(host: workspace.host)
            }
        case .preferences:
            UserPreferencesSettings(model: instructions) { select(.models) }
        case .appearance: options { ChatAppearanceSettings() }
        case .notifications:
            options {
                NotificationOptions(notices: workspace.notices)
                activityButton("Workspace activity", icon: "activity")
            }
        case .menuBar:
            options {
                AstraSettingRow(title: "Workspace activity", detail: "See updates from the menu bar.") {
                    Button("Restore menu bar item") { statusItemResult = restoreStatusItem() }
                }
                if let statusItemResult { Text(statusItemResult).textSelection(.enabled) }
                Text("Open activity with ⇧⌘M.").foregroundStyle(AstraStyle.muted)
                activityButton("Workspace activity", icon: "activity")
            }
        }
    }

    private func options(@ViewBuilder content: () -> some View) -> some View {
        AstraScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(section.rawValue)
                    .font(.system(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)
                content()
            }.frame(maxWidth: Self.optionsWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
        }
    }

    private func select(_ item: SetupSection) {
        guard !instructions.locked else { return }
        switch item {
        case .github: workspace.showTool(.github)
        case .browser: workspace.showTool(.browser)
        case .terminal: workspace.showTool(.terminal)
        case .tasks: workspace.showTasks()
        default:
            if item == .library { workspace.finishLibraryOffer(open: false) }
            section = item
        }
    }

    private func navigation(compact: Bool) -> some View {
        ScrollViewReader { proxy in
            AstraScrollView {
                VStack(spacing: 2) {
                    ForEach(Array(SetupSection.navigation.enumerated()), id: \.element) { index, item in
                        if item == .tasks || item == .models || item == .preferences {
                            Divider().padding(.vertical, compact ? 4 : 10).padding(.horizontal, 8)
                        }
                        navigationItem(item, index: index, compact: compact)
                            .id(item)
                    }
                }
                .padding(compact ? 6 : 12)
            }
            .frame(width: compact ? 52 : 224)
            .background(AstraStyle.rail)
            .accessibilityLabel("Settings sections")
            .onChange(of: section, initial: true) { _, item in proxy.scrollTo(item) }
        }
    }

    private func navigationItem(_ item: SetupSection, index: Int, compact: Bool) -> some View {
        // Preserve the existing numbered shortcuts when adding Widgets.
        let ordinal = index - (SetupSection.navigation.prefix(index).contains(.widgets) ? 1 : 0)
        let key = String((ordinal + 1) % 10)
        let hasShortcut = item != .widgets && ordinal < 10 && !item.isLink
        return Button { select(item) } label: {
            HStack(spacing: 12) {
                item.artwork.font(.system(size: 15)).frame(width: 19).accessibilityHidden(true)
                if !compact {
                    Text(item.label).fontWeight(section == item ? .semibold : .regular)
                    if item.isLink {
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(AstraStyle.muted)
                    }
                }
            }
            .padding(.horizontal, compact ? 8 : 12)
            .frame(maxWidth: .infinity, minHeight: compact ? 33 : 36, alignment: compact ? .center : .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .astraSelection(section == item)
        .keyboardShortcut(hasShortcut ? KeyboardShortcut(KeyEquivalent(Character(key)), modifiers: [.option, .command]) : nil)
        .focused($focusedSection, equals: item)
        .onMoveCommand { direction in
            guard direction == .down || direction == .up else { return }
            let next = index + (direction == .down ? 1 : -1)
            guard SetupSection.navigation.indices.contains(next) else { return }
            let destination = SetupSection.navigation[next]
            if !destination.isLink { select(destination) }
            focusedSection = destination
        }
        .help(hasShortcut ? "\(item.label)  ⌥⌘\(key)" : item.label)
        .accessibilityLabel(item.rawValue)
        .accessibilityIdentifier(item.identifier)
        .accessibilityAddTraits(section == item ? .isSelected : [])
    }

    private func activityButton(_ title: String, icon: String) -> some View {
        Button { workspace.showInbox() } label: { AstraLabel(title, icon: icon) }
    }

    @ViewBuilder private var workspaceOptions: some View {
        let host = workspace.host
        let ready = host.hasLiveSnapshot
        let connected = host.snapshot?.providers.contains { ProviderAccount($0).status == .connected } == true
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                AstraIcon(ready ? "circle-check" : "circle-alert")
                    .foregroundStyle(ready ? Color.green : Color.orange)
                Text(workspace.demo ? "Sample workspace" : ready ? "Workspace connected · " + (host.snapshot?.service ?? "") :
                        host.snapshot == nil ? "Workspace offline" : "Read-only · last known state")
                    .fontWeight(.medium)
                Spacer()
                if !workspace.demo {
                    Button("Check again") { Task { await host.refresh() } }
                }
            }.padding(.bottom, 12)
            if let problem = host.problem {
                Text(verbatim: problem.message).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true).padding(.bottom, 12)
            }
            if ready && !connected {
                AstraSettingRow(title: "Connect an account", detail: "Choose a provider to start chatting.") {
                    Button("Open Models") { select(.models) }.buttonStyle(AstraButtonStyle(primary: true))
                }
            }
            if !workspace.demo {
                BackgroundSettings(host: host)
                Divider()
                DisclosureGroup(isExpanded: $advanced) {
                    VStack(alignment: .leading, spacing: 0) {
                        if advanced { ConcurrencySettings(host: host) }
                        AstraSettingRow(title: "Workspace folder", detail: host.home.path) {
                            WorkspacePathButton(path: host.home.path, actionLabel: "Copy workspace path")
                        }
                        AstraSettingRow(title: "Multplx " + Self.version,
                                        detail: "Diagnostics exclude accounts, paths and messages.") {
                            Button("Export diagnostics…") { exportDiagnostics() }
                        }
                        if let exportResult { Text(exportResult).textSelection(.enabled) }
                    }.padding(.top, 10)
                } label: {
                    Text("Advanced").fontWeight(.medium)
                }.padding(.vertical, 14)
                .accessibilityIdentifier("settings-advanced")
            }
        }
    }

    static var version: String {
        let info = Bundle.main.infoDictionary
        guard let version = info?["CFBundleShortVersionString"] as? String,
              let build = info?["CFBundleVersion"] as? String else { return "Development build" }
        return "\(version) (\(build))"
    }

    static func diagnostics(snapshot: NativeHostSnapshot?, ready: Bool) throws -> Data {
        var summary: [String: Any] = ["version": version, "ready": ready]
        if let snapshot {
            summary["service"] = ["foreground", "background", "recovery"].contains(snapshot.service) ? snapshot.service : "unknown"
            summary["observed_at_ms"] = snapshot.observedAtMs
            summary["agents"] = snapshot.agents.count
            summary["projects"] = snapshot.projects.count
            summary["connections"] = ChatHarness.allCases.map { provider in
                let account = ProviderAccount(snapshot.providers.first { $0.id == provider.rawValue })
                return ["provider": provider.rawValue, "status": account.status.label]
            }
        }
        return try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
    }

    private func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Multplx diagnostics.json"
        guard panel.runModal() == .OK, let path = panel.url else { return }
        do {
            let host = workspace.host
            try Self.diagnostics(snapshot: host.snapshot, ready: host.isReady).write(to: path, options: .atomic)
            exportResult = "Diagnostics exported."
        } catch { exportResult = "Couldn’t save diagnostics. Choose another location." }
    }
}

private struct SettingsDisplayReader: NSViewRepresentable {
    let onChange: (CGSize) -> Void

    func makeNSView(context: Context) -> Reader { Reader(onChange: onChange) }
    func updateNSView(_ reader: Reader, context: Context) { reader.onChange = onChange }

    @MainActor final class Reader: NSView {
        var onChange: (CGSize) -> Void

        init(onChange: @escaping (CGSize) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
            let notifications = NotificationCenter.default
            notifications.addObserver(self, selector: #selector(displayChanged),
                                      name: NSWindow.didChangeScreenNotification, object: nil)
            notifications.addObserver(self, selector: #selector(displayChanged),
                                      name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            displayChanged()
        }

        @objc private func displayChanged() {
            // A sheet binds to its parent window after AppKit attaches it.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window, let screen = window.sheetParent?.screen ?? window.screen else { return }
                onChange(screen.visibleFrame.size)
            }
        }
    }
}
