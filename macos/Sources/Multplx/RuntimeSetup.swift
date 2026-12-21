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
    case library = "Tool library"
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

    @MainActor var artwork: some View { AstraIcon(icon, size: 17) }

    var icon: String {
        switch self {
        case .chat: "message-square"
        case .graph: "rotate-3d"
        case .widgets: "layout-grid"
        case .tasks: "list-checks"
        case .github: "git-branch"
        case .browser: "browser"
        case .terminal: "square-terminal"
        case .workspace: "panels-top-left"
        case .projects: "folders"
        case .models: "coding-agent"
        case .usage: "chart-pie"
        case .library: "library"
        case .mcp: "server"
        case .skills: "skill"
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
    private let returnsToInbox: Bool
    @State private var showsInbox = false
    @State private var approvedAction: ApplicationHandoff?
    @State private var projects: ProjectSettingsModel
    @State private var instructions: PersonalInstructions
    let displayLimit: CGSize?
    @State private var displaySize: CGSize?
    @State private var sectionActivation: NSEvent.EventType?
    @FocusState private var focusedSection: SetupSection?
    @State private var statusItemResult: String?
    @State private var backgroundIssue: String?
    @State private var chooseUpdate = false
    @State private var inspectLegacy = false
    @State private var history: HistoryImportModel?
    @State private var reviewProvider: ChatHarness?
    @State private var exportResult: String?
    @State private var advanced = false
    @AppStorage(MacPreference.menuBarAttention.rawValue) private var menuBarAttention = true
    @AppStorage(MacPreference.privateChatLinks.rawValue) private var privateLinks = false

    init(workspace: Workspace, restoreStatusItem: @escaping () -> String,
         section: SetupSection = .chat, projects: ProjectSettingsModel? = nil, displayLimit: CGSize? = nil,
         reviewProvider: ChatHarness? = nil, approvedAction: ApplicationHandoff? = nil) {
        self.workspace = workspace
        self.restoreStatusItem = restoreStatusItem
        self.displayLimit = displayLimit
        returnsToInbox = approvedAction != nil
        _approvedAction = State(initialValue: approvedAction)
        _reviewProvider = State(initialValue: reviewProvider)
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
                if workspace.application.pendingCount > 0, !returnsToInbox {
                    Button("Open Inbox") { showsInbox = true }
                        .disabled(instructions.locked)
                        .accessibilityIdentifier("settings-open-inbox")
                }
                Button { dismiss() } label: {
                    AstraIcon("x", size: 15)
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
                    .background(AstraPresentationFocus(activation: sectionActivation).allowsHitTesting(false))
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
        .sheet(isPresented: $showsInbox) {
            // Keep a paired command line session alive while reviewing.
            OrbitInbox(workspace: workspace, restoreStatusItem: restoreStatusItem)
                .frame(width: size.width * 0.95, height: size.height * 0.95)
                .workspaceScale(workspace.zoom.scale)
        }
        .onAppear {
            guard let action = approvedAction else { return }
            approvedAction = nil
            perform(action)
        }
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
        case .models:
            ModelsSettings(workspace: workspace)
                .environment(\.reviewConnection, reviewProvider)
                .id(workspace.home)
        case .usage: UsageSettings(workspace: workspace).id(workspace.home)
        case .library: LibrarySettings(workspace: workspace, navigate: select).id(workspace.home)
        case .mcp, .skills:
            VStack(alignment: .leading, spacing: 12) {
                if !workspace.demo {
                    Button { select(.library) } label: {
                        AstraLabel("Open Tool library", icon: "library")
                    }.accessibilityIdentifier("library-open")
                }
                if section == .mcp { MCPSettings(workspace: workspace, navigate: select).id(workspace.home) }
                else { SkillsSettings(workspace: workspace).id(workspace.home) }
            }
        case .workspace:
            options { workspaceOptions }
        case .tools:
            options {
                MacAppUpdateView(workspace: workspace, requested: $chooseUpdate)
                    .onAppear { MacAppUpdateLaunch.reviewAfterLaunch = false }
                UpdateSettings(host: workspace.host)
                LegacySettings(host: workspace.host, requested: $inspectLegacy)
            }
        case .preferences:
            UserPreferencesSettings(model: instructions, application: workspace.application) {
                select(.models)
            }
            .sheet(item: $history) { HistorySheet(model: $0, historyHome: HistoryImportButton.historyHome(workspace)) }
        case .appearance: options { ChatAppearanceSettings() }
        case .notifications:
            options {
                NotificationOptions(notices: workspace.notices)
                activityButton("Workspace activity", icon: "activity")
            }
        case .menuBar:
            options {
                AstraSettingRow(title: "Show attention dot", icon: "bell") {
                    Toggle("Show attention dot", isOn: $menuBarAttention).toggleStyle(.switch).labelsHidden()
                        .accessibilityIdentifier("settings-menu-attention")
                }
                AstraSettingRow(title: "Workspace activity", icon: "panel-top") {
                    Button("Restore menu bar item") { statusItemResult = restoreStatusItem() }
                }
                if let statusItemResult { Text(statusItemResult).textSelection(.enabled) }
                HStack {
                    activityButton("Workspace activity", icon: "activity")
                    Text("⇧⌘M").foregroundStyle(AstraStyle.muted)
                        .accessibilityLabel("Shift Command M")
                }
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

    private func perform(_ action: ApplicationHandoff) {
        guard returnsToInbox, !workspace.demo, !instructions.locked else { return }
        switch action {
        case .section(let destination): select(destination)
        case .recenter: workspace.recenter()
        case .restoreMenuBar:
            statusItemResult = restoreStatusItem()
            select(.menuBar)
        case .githubSignIn:
            select(.github)
            if let site = try? GitHubSite("github.com", kind: .cloud) {
                workspace.github.signIn(workspace.github.standard(site))
            }
        case .githubDisconnect(let reviewed):
            select(.github)
            if workspace.github.connection == reviewed { workspace.github.disconnect() }
        case .githubRefresh(let reviewed):
            select(.github)
            if workspace.github.connection == reviewed { workspace.github.refreshAccess() }
        case .personal(let reviewed):
            Task {
                guard instructions.profile == reviewed, instructions.canOpen else { return }
                await instructions.open()
            }
        case .exportDiagnostics:
            select(.workspace)
            advanced = true
            exportDiagnostics()
        case .chooseUpdate:
            chooseUpdate = true
            select(.tools)
        case .inspectLegacy:
            inspectLegacy = true
            select(.tools)
        case .history:
            if let target = ExtensionSettings.current(workspace.host) {
                history = HistoryImportModel(host: workspace.host, target: target)
            }
        case .connection(let provider):
            reviewProvider = provider
            select(.models)
        case .session(let target):
            workspace.showAgent(target)
        case .background(let enabled):
            backgroundIssue = nil
            select(.workspace)
            Task {
                do { try await workspace.host.switchBackground(enabled) }
                catch { backgroundIssue = error.localizedDescription }
            }
        case .unavailable: break
        }
    }

    private func select(_ item: SetupSection) {
        guard !instructions.locked else { return }
        if item != .models { reviewProvider = nil }
        switch item {
        case .github: workspace.showTool(.github)
        case .browser: workspace.showTool(.browser)
        case .terminal: workspace.showTool(.terminal)
        case .tasks: workspace.showTasks()
        default:
            if item == .library { workspace.finishLibraryOffer(open: false) }
            sectionActivation = NSApp.currentEvent?.type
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
            .frame(width: compact ? 52 : 232)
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
            HStack(spacing: 8) {
                item.artwork.frame(width: 19)
                if !compact {
                    Text(item.label).fontWeight(section == item ? .semibold : .regular)
                    if item.isLink {
                        Spacer(minLength: 0)
                        AstraIcon("arrow-up-right", size: 13).foregroundStyle(AstraStyle.muted)
                    }
                }
            }
            .padding(.horizontal, compact ? 8 : 9)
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
        .help(item == .library ? "Import skills and MCP servers" : hasShortcut ? "\(item.label)  ⌥⌘\(key)" : item.label)
        .accessibilityLabel(item == .library ? "Tool library, import skills and MCP servers" : item.rawValue)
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
                    AstraIconButton("Check again", icon: "refresh") { Task { await host.refresh() } }
                        .help("Refresh workspace status")
                }
            }.padding(.bottom, 12)
            if let problem = host.problem {
                Text(verbatim: problem.message).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true).padding(.bottom, 12)
            }
            if ready && !connected {
                AstraSettingRow(title: "Connect an account to start chatting", icon: "user") {
                    Button("Open Models") { select(.models) }.buttonStyle(AstraButtonStyle(primary: true))
                }
            }
            if !workspace.demo {
                AstraSettingRow(title: "Open chat links in private tabs",
                                detail: "Other links still use the system browser.", icon: "browser") {
                    Toggle("Open chat links in private tabs", isOn: $privateLinks).toggleStyle(.switch).labelsHidden()
                        .accessibilityIdentifier("settings-private-chat-links")
                }
                BackgroundSettings(host: host)
                if let backgroundIssue { Text(verbatim: backgroundIssue).foregroundStyle(.orange) }
                Divider()
                AstraDisclosure("Advanced", isExpanded: $advanced) {
                    VStack(alignment: .leading, spacing: 0) {
                        ConcurrencySettings(host: host)
                        AstraSettingRow(title: "Workspace folder", icon: "folder") {
                            WorkspacePathButton(path: host.home.path, actionLabel: "Copy workspace path")
                        }
                        AstraSettingRow(title: "Multplx " + Self.version,
                                        detail: "Diagnostics exclude accounts, paths and messages.", icon: "inspect") {
                            Button { exportDiagnostics() } label: { AstraLabel("Export diagnostics…", icon: "export") }
                        }
                        if let exportResult { Text(exportResult).textSelection(.enabled) }
                    }.padding(.top, 10)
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
