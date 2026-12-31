import SwiftUI

struct RuntimeSetup: View {
    let workspace: Workspace
    let restoreStatusItem: () -> String
    let displayLimit: CGSize?
    private let onClose: (() -> Void)?
    private let returnsToInbox: Bool
    private let initialSection: SetupSection
    @Environment(\.dismiss) private var dismiss
    @State private var section: SetupSection
    @State private var visited: Set<SetupSection>
    @State private var search = SettingsSearch()
    @State private var reveal: SettingsReveal?
    @State private var showsInbox = false
    @State private var confirmDiscard = false
    @State private var approvedAction: ApplicationHandoff?
    @State private var projects: ProjectSettingsModel
    @State private var instructionsOwner = UUID()
    private var instructions: PersonalInstructions { workspace.personalInstructions }
    @State private var statusItemResult: String?
    @State private var backgroundIssue: String?
    @State private var chooseUpdate = false
    @State private var inspectLegacy = false
    @State private var reviewProvider: ChatHarness?
    @State private var exportResult: String?

    init(workspace: Workspace, restoreStatusItem: @escaping () -> String,
         section: SetupSection = .chat, projects: ProjectSettingsModel? = nil, displayLimit: CGSize? = nil,
         reviewProvider: ChatHarness? = nil, approvedAction: ApplicationHandoff? = nil,
         onClose: (() -> Void)? = nil) {
        self.workspace = workspace
        self.restoreStatusItem = restoreStatusItem
        self.displayLimit = displayLimit
        self.onClose = onClose
        returnsToInbox = approvedAction != nil
        _approvedAction = State(initialValue: approvedAction)
        _reviewProvider = State(initialValue: reviewProvider)
        let update = MacAppUpdateLaunch.reviewAfterLaunch && [.chat, .workspace].contains(section)
        initialSection = update ? .tools : section
        let destination = initialSection.isLink ? .chat : initialSection.destination
        _section = State(initialValue: destination)
        _visited = State(initialValue: [destination])
        _reveal = State(initialValue: initialSection.legacyTarget.map { SettingsReveal(target: $0) })
        _projects = State(initialValue: projects ?? ProjectSettingsModel(environment: workspace.settingsEnvironment))
    }

    private var registry: SettingsRegistry {
        // Match conditional controls without indexing the values they contain.
        guard search.filtering else { return .init(demo: workspace.demo) }
        let usage = UsageCache.Scope(displaying: workspace.host, home: workspace.demo ? nil : workspace.home)
        let history = workspace.application.state?.history ?? []
        let available = SettingsAvailability(
            githubConnected: workspace.github.connection?.account.registration.usesCLI == false,
            instructionsEditable: instructions.editing && !instructions.profileChanged ||
                instructions.canOpen && instructions.issue == nil,
            importedUsage: usage.flatMap { workspace.usageCache.imported(for: $0) } != nil,
            canUndo: history.contains { $0.undoable },
            hasGroups: projects.catalog == nil
                ? !workspace.demo && workspace.host.snapshot?.groups.isEmpty == false
                : projects.directory.sections.contains { $0.group != nil }
        )
        var hidden = available.hidden
        if workspace.secretSettingsScope == nil {
            hidden.formUnion(["secrets.add", "secrets.list"])
        }
        if usage == nil {
            hidden.formUnion(["usage.period", "usage.tokens", "usage.limits", "usage.refresh", "usage.import"])
        }
        if workspace.home != workspace.host.home {
            hidden.formUnion(SettingsRegistry.controls.filter {
                [.skills, .library, .mcp].contains($0.section) && $0.id != "library.info"
            }.map(\.id))
        }
        if HomebrewUpdateCheck.running(.main) == nil { hidden.insert("tools.automatic") }
        if workspace.application.pendingCount == 0 { hidden.insert("preferences.inbox") }
        if workspace.application.state?.values["application.cli_access"] != .boolean(true) {
            hidden.insert("preferences.pair")
        }
        if workspace.application.state == nil {
            hidden.formUnion(["preferences.history", "preferences.workers", "preferences.proposals", "preferences.cli"])
        }

        if PromptSuggestionPreference(workspace.host.snapshot) == nil { hidden.insert("chat.suggestions") }
        var controls: [ModelControl] = []
        var efforts: [String] = []
        if let snapshot = workspace.host.snapshot, let agent = snapshot.settingsAgent(workspace.settingsTarget) {
            let review = AgentSettings(agent: agent, snapshot: snapshot)
            if let choice = review.choice, let provider = review.provider {
                controls = provider.controls[choice.model] ?? []
                efforts = choice.efforts(in: provider).map(ModelChoice.effortName)
            }
        } else {
            hidden.formUnion(["chat.model", "chat.effort", "chat.permissions", "chat.busy"])
        }
        return SettingsRegistry(demo: workspace.demo, hidden: hidden, options: controls, efforts: efforts,
                                widgets: workspace.widgets.extensions.items)
    }

    static func size(on display: CGSize?, scale: CGFloat) -> CGSize {
        let display = display ?? CGSize(width: 1024, height: 672)
        return CGSize(width: display.width / scale, height: display.height / scale)
    }

    private var locked: Bool { instructions.busy || workspace.widgets.quitting }

    var body: some View {
        let size = Self.size(on: displayLimit, scale: workspace.zoom.scale)
        let margin = SettingsLayout.margin(for: size.width)
        let covered = workspace.widgetOverlay != nil
        HStack(alignment: .top, spacing: 0) {
            SettingsSidebar(section: section, registry: registry,
                            width: SettingsLayout.sidebarWidth(for: size.width), height: size.height,
                            search: $search) { show($0, target: $1) }
            Divider()
            panes
                .overlay(alignment: .topTrailing) { closeButton }
                .padding(.horizontal, margin)
                .padding(.top, size.height < 640 ? 14 : 26)
                .padding(.bottom, 18)
        }
        .font(SettingsLayout.rowFont)
        .frame(width: size.width, height: size.height)
        .astraPanel()
        .contentShape(Rectangle())
        .accessibilityElement(children: covered ? .ignore : .contain)
        .accessibilityIdentifier(covered ? "" : "settings-window")
        .accessibilityHidden(covered)
        .accessibilitySortPriority(covered ? 0 : 1)
        .workspaceScale(workspace.zoom.scale)
        .disabled(workspace.widgets.quitting)
        .interactiveDismissDisabled(locked || instructions.hasUnsavedChanges)
        .environment(workspace.host)
        .environment(\.openModelSettings, { select(.models) })
        .background {
            if onClose != nil {
                AstraModalBackdrop(color: .clear, disabled: locked) { cancel() }
                    .allowsHitTesting(false)
            } else {
                Color.clear.astraModalClose(disabled: locked) { close() }
            }
        }
        .astraAlert("Discard changes to personal instructions?", isPresented: $confirmDiscard) {
            Button("Keep editing", role: .cancel) { select(.instructions) }
            Button("Discard changes", role: .destructive) {
                guard !locked else { return }
                instructions.cancel()
                finish()
            }
        } message: {
            Text("Your edits haven’t been saved.")
        }
        .sheet(isPresented: $showsInbox) {
            OrbitInbox(workspace: workspace, maximumHeight: size.height * 0.92)
                .frame(width: min(700, size.width * 0.92))
                .workspaceScale(workspace.zoom.scale)
        }
        .onChange(of: workspace.sheet?.id) { _, _ in
            // External shortcuts can redirect an open overlay. Keep its drafts.
            guard onClose != nil else { return }
            switch workspace.sheet {
            case .modelSetup: reviewProvider = nil; select(.models)
            case .accountReview(let provider): reviewProvider = provider; select(.models)
            case .githubSetup: select(.github)
            case .librarySetup: select(.library)
            case .setup: select(.chat)
            default: break
            }
        }
        // A pending approved action belongs to this presentation. Retain it
        // through a file read/write, then consume once, even on an existing tab.
        .onChange(of: instructions.busy ? nil : workspace.settingsHandoff?.id, initial: true) { _, pending in
            if onClose != nil, pending != nil, let action = workspace.takeSettingsHandoff() {
                perform(action)
            }
        }
        .onAppear {
            instructions.attach(instructionsOwner)
            if let action = approvedAction {
                approvedAction = nil
                perform(action)
            } else if initialSection.isLink {
                select(initialSection)
            }
        }
        .onDisappear { instructions.detach(instructionsOwner) }
    }

    /// Mount on first visit. Hiding a pane keeps its scroll view, local search,
    /// selections and editor identity alive without leaving controls interactive.
    private var panes: some View {
        ZStack(alignment: .topLeading) {
            ForEach(SetupSection.navigation.filter(visited.contains)) { item in
                let active = section == item
                page(item)
                    .environment(\.settingsPageActive, active)
                    .environment(\.settingsReveal, active ? reveal : nil)
                    .disabled(!active)
                    .allowsHitTesting(active)
                    .accessibilityHidden(!active)
                    .opacity(active ? 1 : 0)
                    .zIndex(active ? 1 : 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .buttonStyle(AstraButtonStyle())
        .task(id: reveal) {
            guard let request = reveal else { return }
            try? await Task.sleep(for: .seconds(1.8))
            if !Task.isCancelled, reveal == request { reveal = nil }
        }
    }

    @ViewBuilder private func page(_ item: SetupSection) -> some View {
        switch item {
        case .chat:
            ChatSettings(host: workspace.host, target: workspace.settingsTarget, navigate: select)
        case .appearance: ChatAppearanceSettings()
        case .instructions: PersonalInstructionsSettings(model: instructions) { select(.models) }
        case .widgets: WidgetSettings(workspace: workspace)
        case .projects: ProjectSettings(model: projects, home: workspace.demo ? nil : workspace.home).id(workspace.home)
        case .github: GitHubSettings(workspace: workspace)
        case .models:
            ModelsSettings(workspace: workspace)
                .environment(\.reviewConnection, reviewProvider)
                .id(workspace.home)
        case .usage: UsageSettings(workspace: workspace).id(workspace.home)
        case .library: LibrarySettings(workspace: workspace, navigate: select).id(workspace.home)
        case .mcp: MCPSettings(workspace: workspace, navigate: select).id(workspace.home)
        case .secrets: SecretsSettings(workspace: workspace)
        case .skills: SkillsSettings(workspace: workspace).id(workspace.home)
        case .preferences:
            UserPreferencesSettings(workspace: workspace, restoreStatusItem: restoreStatusItem,
                                    statusItemResult: $statusItemResult, backgroundIssue: $backgroundIssue) {
                if returnsToInbox || workspace.settingsReturnsToInbox { close() } else { showsInbox = true }
            }
        case .tools:
            UpdatesRecoverySettings(workspace: workspace, chooseUpdate: $chooseUpdate,
                                    inspectLegacy: $inspectLegacy) { supportTools }
        case .workspace, .graph, .notifications, .menuBar, .tasks:
            EmptyView() // Legacy requests route through select before mounting.
        }
    }

    private var closeButton: some View {
        Button { close() } label: {
            AstraIcon("x", size: 16).foregroundStyle(AstraStyle.muted)
                .frame(width: 32, height: 34).contentShape(Rectangle())
        }
        .astraButtonStyle(.plain).astraSelection(false)
        .keyboardShortcut(search.query.isEmpty ? .cancelAction : nil)
        .disabled(locked)
        .accessibilityLabel("Done").help("Close settings (Esc)")
        .accessibilityIdentifier("settings-close")
        // At fractional zoom the pane's accessibility group can claim
        // the pinned button's center even with room reserved in the header.
        .accessibilitySortPriority(1)
    }

    private func cancel() {
        if !search.query.isEmpty { search.query = "" } else { close() }
    }

    private func close() {
        guard !locked else { return }
        if instructions.hasUnsavedChanges { confirmDiscard = true } else { finish() }
    }

    private func finish() {
        if let onClose { onClose() } else { dismiss() }
    }

    private func select(_ item: SetupSection) { show(item, target: item.legacyTarget) }

    private func show(_ item: SetupSection, target: String?) {
        if item != .models { reviewProvider = nil }
        switch item {
        case .tasks: workspace.showTasks()
        default:
            if item == .library, target == nil { workspace.finishLibraryOffer(open: false) }
            visited.insert(item.destination)
            section = item.destination
            reveal = target.map { SettingsReveal(target: $0) }
        }
    }

    private func perform(_ action: ApplicationHandoff) {
        guard !workspace.demo else { return }
        switch action {
        case .section(let destination): select(destination)
        case .recenter: workspace.recenter()
        case .restoreMenuBar:
            statusItemResult = restoreStatusItem()
            select(.menuBar)
        case .githubSignIn:
            // The approval opens account discovery. Only a user's choice of
            // host and identity may initiate authentication or a CLI switch.
            let alreadyVisible = section == .github
            show(.github, target: "github.hosts")
            if alreadyVisible { workspace.github.refreshAccounts() }
        case .githubDisconnect(let reviewed):
            select(.github)
            if workspace.github.connection == reviewed { workspace.github.disconnect() }
        case .githubRefresh(let reviewed):
            select(.github)
            if workspace.github.connection == reviewed { workspace.github.refreshAccess() }
        case .personal(let reviewed):
            Task {
                guard instructions.profile == reviewed, !instructions.profileChanged else { return }
                if instructions.canOpen { await instructions.open() }
                if instructions.profile == reviewed, !instructions.profileChanged { select(.instructions) }
            }
        case .exportDiagnostics:
            show(.tools, target: "tools.diagnostics")
            exportDiagnostics()
        case .chooseUpdate:
            chooseUpdate = true
            select(.tools)
        case .inspectLegacy:
            inspectLegacy = true
            select(.tools)
        case .connection(let provider):
            reviewProvider = provider
            select(.models)
        case .session(let target):
            workspace.showAgent(target)
        case .background(let enabled):
            backgroundIssue = nil
            show(.preferences, target: "preferences.background")
            Task {
                do { try await workspace.host.switchBackground(enabled) }
                catch { backgroundIssue = error.localizedDescription }
            }
        case .unavailable: break
        }
    }

    @ViewBuilder private var supportTools: some View {
        let host = workspace.host
        let ready = host.hasLiveSnapshot
        let connected = host.snapshot?.providers.contains { ProviderAccount($0).status == .connected } == true
        SettingsGroup("Support") {
            HStack(spacing: 8) {
                AstraIcon(ready ? "circle-check" : "circle-alert").foregroundStyle(AstraStyle.muted)
                Text(workspace.demo ? "Sample workspace" : ready ? "Workspace connected · " + (host.snapshot?.service ?? "") :
                        host.snapshot == nil ? "Workspace offline" : "Read-only · last known state")
                Spacer()
                if !workspace.demo {
                    AstraIconButton("Check again", icon: "refresh") { Task { await host.refresh() } }
                        .help("Refresh workspace status")
                        .accessibilityIdentifier("settings-workspace-refresh")
                }
            }
            .frame(minHeight: SettingsLayout.rowHeight)
            .settingsTarget("tools.workspace")
            if let problem = host.problem {
                Text(verbatim: problem.message).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true).padding(.bottom, 12)
            }
            if ready && !connected {
                AstraSettingRow(title: "Connect an account to start chatting", icon: "user") {
                    Button("Open Models") { select(.models) }
                }
            }
            if !workspace.demo {
                AstraSettingRow(title: "Workspace folder", icon: "folder") {
                    WorkspacePathButton(path: host.home.path, actionLabel: "Copy workspace path")
                }.settingsTarget("tools.folder")
                AstraSettingRow(title: "Multplx " + Self.version,
                                detail: "Diagnostics exclude accounts, paths and messages.", icon: "inspect") {
                    Button { exportDiagnostics() } label: { AstraLabel("Export diagnostics…", icon: "export") }
                }.settingsTarget("tools.diagnostics")
                if let exportResult { Text(exportResult).textSelection(.enabled) }
            }
            ProviderSupportTools(workspace: workspace).settingsTarget("tools.providers")
        }
        SettingsGroup("Graph") {
            OrbitGraphSettings(workspace: workspace)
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
