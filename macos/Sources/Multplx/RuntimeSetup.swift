import SwiftUI

enum SetupSection: String, CaseIterable, Identifiable {
    case workspace = "Workspace"
    case projects = "Projects"
    case models = "Models"
    case usage = "Usage"
    case mcp = "MCP"
    case skills = "Skills"
    case tools = "Local tools"
    case appearance = "Chat appearance"
    case notifications = "Notifications"
    case menuBar = "Menu bar"

    var id: Self { self }
    var identifier: String {
        switch self {
        case .models, .usage, .mcp, .skills: "settings-" + rawValue.lowercased()
        default: "settings-" + icon
        }
    }
    var icon: String {
        switch self {
        case .workspace: "panels-top-left"
        case .projects: "folders"
        case .models: "coding-agent"
        case .usage: "chart-pie"
        case .mcp: "network"
        case .skills: "file-code"
        case .tools: "square-terminal"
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
    let displayLimit: CGSize?
    @State private var displaySize: CGSize?
    @FocusState private var focusedSection: SetupSection?
    @State private var command: ConsoleCommand?
    @State private var commandTitle = ""
    @State private var finished = false
    @State private var confirmUpgrade = false
    @State private var diagnostics = false
    @State private var statusItemResult: String?
    @State private var installationError: String?
    private var environment: [String: String] { workspace.settingsEnvironment }
    private var installed: URL? { try? ChatRuntime.launcherURL(environment: environment) }
    private func tool(_ name: String) -> URL? { ChatRuntime.findExecutable(name, environment: environment) }

    init(workspace: Workspace, restoreStatusItem: @escaping () -> String,
         section: SetupSection = .workspace, projects: ProjectSettingsModel? = nil, displayLimit: CGSize? = nil) {
        self.workspace = workspace
        self.restoreStatusItem = restoreStatusItem
        self.displayLimit = displayLimit
        _section = State(initialValue: section)
        _projects = State(initialValue: projects ?? ProjectSettingsModel(environment: workspace.settingsEnvironment))
    }

    static func size(on display: CGSize?, scale: CGFloat) -> CGSize {
        let display = display ?? CGSize(width: 1024, height: 672)
        return CGSize(width: min(1280, floor(display.width * 0.9 / scale)),
                      height: min(900, floor(display.height * 0.9 / scale)))
    }

    var body: some View {
        let size = Self.size(on: displayLimit ?? displaySize ?? NSScreen.main?.visibleFrame.size,
                             scale: workspace.zoom.scale)
        let compact = size.width < 820
        let inset: CGFloat = compact ? 12 : 24
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: AppBrand.workspaceMark).renderingMode(.template).resizable()
                    .scaledToFit().frame(width: 31, height: 22).accessibilityHidden(true)
                Text(command == nil ? "Workspace settings" : commandTitle)
                    .font(.system(size: 19, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                if command != nil && finished {
                    Button("Back") { command = nil; finished = false }
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(command != nil && !finished)
            }
            .buttonStyle(AstraButtonStyle())
            .padding(.horizontal, inset)
            .frame(height: compact ? 50 : 60)
            Divider()
            if let command {
                ConsolePane(command: command, onExit: { _ in
                    finished = true
                    Task { await workspace.reconcile(); await workspace.store.refresh(); workspace.chat.reconnect() }
                }).padding(inset)
            } else {
                HStack(alignment: .top, spacing: 0) {
                    navigation(compact: compact)
                    Divider()
                    page
                        .id(section)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .buttonStyle(AstraButtonStyle())
                        .padding(.horizontal, inset).padding(.vertical, compact ? 10 : 16)
                }
            }
        }
        .font(.system(size: 14))
        .frame(width: size.width, height: size.height)
        .workspaceScale(workspace.zoom.scale)
        .background(ConsoleDisplayReader { displaySize = $0 }.allowsHitTesting(false))
        .astraPanel()
        .interactiveDismissDisabled(command != nil && !finished)
        .sheet(isPresented: $confirmUpgrade) {
            VStack(alignment: .leading, spacing: 18) {
                Text("Review upgrade and cleanup?").font(.system(size: 18, weight: .semibold))
                Text("Save active work first. This installs the runtime included with Multplx. The installer will ask before stopping managed sessions or cleaning up stale records.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Cancel") { confirmUpgrade = false }.keyboardShortcut(.cancelAction)
                    Button("Review upgrade") { confirmUpgrade = false; install("upgrade") }
                        .buttonStyle(AstraButtonStyle(primary: true))
                }
            }.padding(24).frame(width: 465).buttonStyle(AstraButtonStyle()).astraPanel()
        }
    }

    @ViewBuilder private var page: some View {
        switch section {
        case .projects:
            ProjectSettings(model: projects, home: workspace.demo ? nil : workspace.home)
                .id(workspace.home)
        case .models: ModelsSettings(workspace: workspace).id(workspace.home)
        case .usage: UsageSettings(workspace: workspace).id(workspace.home)
        case .mcp: MCPSettings(workspace: workspace).id(workspace.home)
        case .skills: SkillsSettings(workspace: workspace).id(workspace.home)
        case .workspace:
            options(diagnostics ? "Workspace checks" : "Local workspace") { workspaceOptions }
        case .tools: options { tools }
        case .appearance: options { ChatAppearanceSettings() }
        case .notifications:
            options {
                NotificationOptions(notices: workspace.notices)
                activityButton("Preview menu bar", icon: "panel-top")
            }
        case .menuBar:
            options {
                AstraSettingRow(title: "Multplx item", detail: "Show activity without opening the workspace.") {
                    Button("Restore menu bar item") { statusItemResult = restoreStatusItem() }
                }
                if let statusItemResult { Text(statusItemResult).textSelection(.enabled) }
                Text("Open Workspace Activity with ⇧⌘M.").foregroundStyle(AstraStyle.muted)
                activityButton("Workspace activity", icon: "activity")
            }
        }
    }

    private func options(_ title: String? = nil, @ViewBuilder content: () -> some View) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(title ?? section.rawValue)
                    .font(.system(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)
                if let installationError { warning(installationError) }
                content()
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func select(_ item: SetupSection) {
        section = item
        diagnostics = false
    }

    private func navigation(compact: Bool) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(Array(SetupSection.allCases.enumerated()), id: \.element) { index, item in
                        if item == .models || item == .tools {
                            Divider().padding(.vertical, compact ? 4 : 10).padding(.horizontal, 8)
                        }
                        navigationItem(item, index: index, compact: compact)
                            .id(item)
                    }
                }
                .padding(compact ? 6 : 12)
            }
            .frame(width: compact ? 52 : 210)
            .background(AstraStyle.rail)
            .accessibilityLabel("Settings sections")
            .onChange(of: section, initial: true) { _, item in proxy.scrollTo(item) }
        }
    }

    private func navigationItem(_ item: SetupSection, index: Int, compact: Bool) -> some View {
        let key = String((index + 1) % 10)
        return Button { select(item) } label: {
            HStack(spacing: 12) {
                AstraIcon(item.icon, size: 18)
                if !compact {
                    Text(item.rawValue).fontWeight(section == item ? .semibold : .medium)
                }
            }
            .padding(.horizontal, compact ? 8 : 12)
            .frame(maxWidth: .infinity, minHeight: compact ? 35 : 40, alignment: compact ? .center : .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .astraSelection(section == item)
        .keyboardShortcut(KeyEquivalent(Character(key)), modifiers: [.option, .command])
        .focused($focusedSection, equals: item)
        .onMoveCommand { direction in
            guard direction == .down || direction == .up else { return }
            let next = index + (direction == .down ? 1 : -1)
            guard SetupSection.allCases.indices.contains(next) else { return }
            let destination = SetupSection.allCases[next]
            select(destination)
            focusedSection = destination
        }
        .help("\(item.rawValue)  ⌥⌘\(key)")
        .accessibilityLabel(item.rawValue)
        .accessibilityIdentifier(item.identifier)
        .accessibilityAddTraits(section == item ? .isSelected : [])
    }

    private func activityButton(_ title: String, icon: String) -> some View {
        Button { workspace.sheet = .activity } label: { AstraLabel(title, icon: icon) }
    }

    @ViewBuilder private var workspaceOptions: some View {
        if let error = workspace.startupError { warning(error) }
        if let warningMessage = workspace.diagnosticsWarning { warning(warningMessage) }
        if diagnostics {
            diagnosticsReport
        } else if let installed {
            HStack {
                AstraLabel("Multplx installed", icon: "circle-check").fixedSize()
                Spacer()
                WorkspacePathButton(path: installed.path, actionLabel: "Copy launcher path")
            }.padding(14).astraCard()
            VStack(spacing: 0) {
                OrchestratorModelSetting(workspace: workspace)
                ConversationSetting(controller: workspace.chat, available: workspace.home != nil)
                AstraSettingRow(title: "Workspace checks", detail: "Check projects and local services.") {
                    Button("Run diagnostics") {
                        diagnostics = true
                        Task { await workspace.checkWorkspace(full: true) }
                    }.disabled(workspace.checking || workspace.home == nil)
                }
                if workspace.checking { WorkspaceLoading("Running workspace checks…") }
                if let count = workspace.report?.problems.count, count > 0 {
                    Button("Startup checks · \(count) to review") { diagnostics = true }
                        .padding(.bottom, 12)
                }
                reconciliation
                AstraSettingRow(title: "Runtime", detail: "Included with this app.") {
                    Button("Review upgrade and cleanup…") { confirmUpgrade = true }
                }
                AstraSettingRow(title: "Terminal workspace", detail: "Manage projects and providers.") {
                    Button("Open Multplx CLI") { launch(installed, [], title: "Terminal workspace") }
                }
            }
            Text("Allow folder access if macOS asks to include registered projects in diagnostics.")
                .foregroundStyle(AstraStyle.muted)
            if let path = workspace.store.snapshot?.home ?? workspace.home?.path {
                workspaceLocation(path)
            }
        } else {
            runtimeInstall
            Button("Local tools") { select(.tools) }
        }
    }

    private func workspaceLocation(_ path: String) -> some View {
        HStack(spacing: 6) {
            AstraLabel("Workspace folder", icon: "folder")
            WorkspacePathButton(path: path, actionLabel: "Copy workspace path")
        }.foregroundStyle(AstraStyle.muted)
    }

    @ViewBuilder private var diagnosticsReport: some View {
        if workspace.checking {
            WorkspaceLoading("Running workspace checks…")
            Text("Allow folder access if macOS asks to include registered projects in diagnostics.")
        } else if let report = workspace.report, workspace.diagnosticsWarning == nil {
            AstraLabel(report.problems.isEmpty ? "Workspace checks passed" : "\(report.problems.count) to review",
                       icon: report.problems.isEmpty ? "circle-check" : "circle-alert")
                .frame(maxWidth: .infinity, alignment: .leading).padding(14).astraCard()
            if let snapshot = workspace.store.snapshot {
                workspaceLocation(snapshot.home)
                Text("Registered projects · \(snapshot.projects.filter(\.registered).count)")
                    .foregroundStyle(AstraStyle.muted)
            }
            reconciliation
            ForEach(report.findings.indices, id: \.self) { index in
                let item = report.findings[index]
                Divider()
                AstraLabel(item.isPreviousSessionLock ? "Previous session lock" : item.name,
                           icon: ["WARN", "FAIL"].contains(item.severity) ? "circle-alert" : "circle-check")
                    .fontWeight(.medium)
                Text(verbatim: item.message).textSelection(.enabled).foregroundStyle(AstraStyle.muted)
                if item.isPreviousSessionLock {
                    Text("Start or resume a managed conversation to claim the workspace during startup.")
                }
            }
        }
        Button("Back") { diagnostics = false }
    }

    @ViewBuilder private var reconciliation: some View {
        let tasks = workspace.store.snapshot?.tasks.filter(\.isReconciliation) ?? []
        if !tasks.isEmpty {
            DisclosureGroup("Inspect work needing reconciliation (\(tasks.count))") {
                ForEach(tasks) { task in
                    Button {
                        workspace.showTask(task.id)
                        dismiss()
                    } label: {
                        AstraLabel(task.title, icon: "arrow-up-right")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }.padding(.bottom, 12)
        }
    }

    private var tools: some View {
        VStack(alignment: .leading, spacing: 0) {
            if installed == nil { runtimeInstall }
            else { AstraLabel("Multplx installed", icon: "circle-check").padding(.bottom, 14) }
            let missing = ["tmux", "jq", "gh"].filter { tool($0) == nil }
            AstraSettingRow(title: "tmux, jq and GitHub CLI", detail: missing.isEmpty ? "Available" : "Missing " + missing.joined(separator: ", ")) {
                if missing.isEmpty { AstraIcon("circle-check") }
                else if let brew = tool("brew") {
                    Button("Install missing tools with Homebrew") {
                        launch(brew, ["install"] + missing, title: "Install local tools")
                    }
                } else if let url = URL(string: "https://brew.sh") { Link("Get Homebrew", destination: url) }
            }
            AstraSettingRow(title: "Model providers", detail: "Manage provider tools and accounts in Models.") {
                Button("Open Models") { select(.models) }
            }
            Text("Installation uses your macOS user account.").foregroundStyle(AstraStyle.muted).padding(.top, 12)
        }
    }

    private var runtimeInstall: some View {
        AstraSettingRow(title: "Multplx runtime", detail: "Create a shared workspace for the app and CLI.") {
            if workspace.installing { WorkspaceLoading("Installing Multplx…") }
            else { Button("Install Multplx") { install("install") }.buttonStyle(AstraButtonStyle(primary: true)) }
        }
    }

    private func warning(_ message: String) -> some View {
        AstraLabel(message, icon: "circle-alert").textSelection(.enabled).padding(12).astraCard()
    }

    private func install(_ action: String) {
        guard let script = Bundle.main.url(forResource: "RuntimeSetup", withExtension: "sh") else {
            installationError = "The bundled installer is missing. Reopen the packaged Multplx app."
            return
        }
        installationError = nil
        launch(URL(fileURLWithPath: "/bin/bash"), [script.path, action], title: action == "install" ? "Install Multplx" : "Upgrade Multplx")
    }

    private func launch(_ executable: URL, _ arguments: [String], title: String) {
        commandTitle = title
        command = (executable, arguments, environment)
    }
}

private struct ConversationSetting: View {
    @ObservedObject var controller: ChatController
    let available: Bool

    var body: some View {
        let detail = [controller.primaryProvider?.displayName, controller.status.label].compactMap { $0 }.joined(separator: " · ")
        AstraSettingRow(title: "Conversation", detail: detail) {
            Button("Reconnect Chat", action: controller.reconnectFromWorkspace)
                .disabled(!available || controller.changingConversation)
        }
    }
}
