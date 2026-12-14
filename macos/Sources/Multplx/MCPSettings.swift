import SwiftUI

struct MCPSettings: View {
    let workspace: Workspace
    @ObservedObject private var chat: ChatController

    init(workspace: Workspace) {
        self.workspace = workspace
        chat = workspace.chat
    }

    var body: some View {
        if !workspace.demo, let home = workspace.home {
            MCPSettingsPane(model: MCPSettingsModel(environment: workspace.settingsEnvironment),
                            home: home, live: chat.liveMCP, canReload: chat.canReloadMCP,
                            canReloadPi: chat.canReloadPiMCP) { change in
                guard workspace.home == home else { return }
                await chat.refreshMCP(home: home, reload: change.reloadCodex,
                                      piAdd: change.piAdd, piRemove: change.piRemove)
            }.id(home)
        } else {
            VStack(alignment: .leading, spacing: 16) {
                Text("MCP tools").font(.system(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text("Connect a workspace to manage MCP servers.").foregroundStyle(AstraStyle.muted)
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

struct MCPSettingsPane: View {
    @State var model: MCPSettingsModel
    let home: URL
    let live: MCPLiveSnapshot
    let canReload: Bool
    let canReloadPi: Bool
    let refresh: @MainActor (MCPRefresh) async -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if case .list = model.screen {
                HStack(spacing: 10) {
                    title("MCP tools")
                    Spacer(minLength: 0)
                    if model.busy { ProgressView().controlSize(.small) }
                    Button(action: submit) { AstraIcon("rotate-cw") }
                        .help("Refresh servers and tools")
                        .accessibilityLabel("Refresh servers and tools")
                        .accessibilityIdentifier("mcp-refresh")
                    Button { model.show(.add) } label: { AstraLabel("Add server", icon: "plus") }
                        .buttonStyle(AstraButtonStyle(primary: true))
                        .disabled(model.inventory == nil)
                        .accessibilityIdentifier("mcp-add")
                }.disabled(model.busy)
                ScrollView { inventory.frame(maxWidth: .infinity, alignment: .leading) }
            } else {
                edit
            }
        }
        .task {
            guard case .list = model.screen else { return }
            await model.submit(home: home, live: live, refresh: refresh)
        }
    }

    private func submit() {
        Task { await model.submit(home: home, live: live, refresh: refresh) }
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.system(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text).font(.system(size: 13)).foregroundStyle(AstraStyle.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var error: some View {
        if let message = model.error {
            AstraLabel(message, icon: "circle-alert").fixedSize(horizontal: false, vertical: true)
                .padding(12).frame(maxWidth: .infinity, alignment: .leading).astraCard()
        }
    }

    private var inventory: some View {
        @Bindable var model = model
        let rows = (model.inventory ?? MCPInventory(servers: [], warnings: [])).rows(live: live)
        let visible = rows.indices.filter { rows[$0].matches(model.search) }
        return VStack(alignment: .leading, spacing: 14) {
            error
            if let result = model.result {
                AstraLabel(result, icon: "circle-check").fontWeight(.medium)
            }
            if !live.detail.isEmpty { note(live.detail) }
            ForEach(model.inventory?.warnings ?? [], id: \.self) { warning in
                AstraLabel(warning, icon: "triangle-alert").font(.system(size: 13))
            }
            if !rows.isEmpty {
                HStack(spacing: 12) {
                    HStack {
                        AstraIcon("search").foregroundStyle(AstraStyle.muted)
                        TextField("Search servers or tools", text: $model.search)
                            .accessibilityIdentifier("mcp-search")
                        if !model.search.isEmpty {
                            Button { model.search = "" } label: { AstraIcon("circle-x") }
                                .buttonStyle(.plain).accessibilityLabel("Clear search")
                        }
                    }.astraField()
                    if canReload {
                        Button("Reload Codex…") { model.show(.reload) }
                            .help("Reload MCP configuration for all threads on the connected Codex app server.")
                            .disabled(model.busy)
                    }
                }
                if visible.isEmpty { note("No matching servers or tools.") }
                LazyVStack(spacing: 10) {
                    ForEach(visible, id: \.self) { index in
                        let row = rows[index]
                        MCPServerCard(row: row, expanded: model.expanded == index, busy: model.busy) {
                            model.expanded = model.expanded == index ? nil : index
                        } remove: { server in model.show(.remove(server)) }
                    }
                }
            } else if model.inventory != nil {
                VStack(spacing: 8) {
                    AstraIcon("network", size: 28)
                    Text("No servers found").fontWeight(.semibold)
                    note("Add a local command or a server URL to make its tools available to your agents.")
                }.frame(maxWidth: .infinity).padding(24).astraCard()
            }
            if model.inventory != nil {
                note("New agents inherit their provider settings. Existing coordinators and workers may need a restart.")
            }
        }
    }

    @ViewBuilder private var edit: some View {
        switch model.screen {
        case .list: EmptyView()
        case .add:
            title("Add MCP server")
            ScrollView { MCPServerForm(draft: $model.draft) }
            controls("Review")
        case .confirmAdd(let draft):
            // SwiftUI may still render disclosure rows after the editable draft has been cleared.
            // Render and submit the same immutable snapshot, including repeated argument values.
            title("Review server")
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        AstraIcon(draft.remote ? "network" : "square-terminal", size: 22)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(draft.name).fontWeight(.semibold)
                            if draft.remote {
                                note(URLComponents(string: draft.address)?.host ?? "Remote server")
                            } else {
                                note((draft.command as NSString).lastPathComponent + " · Local command")
                            }
                        }
                        if !draft.remote, draft.command.hasPrefix("/") {
                            WorkspacePathButton(path: draft.command, actionLabel: "Copy executable path")
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(16).astraCard()
                    DisclosureGroup(draft.remote ? "Review URL" : "Review command and arguments") {
                        VStack(alignment: .leading, spacing: 8) {
                            if draft.remote {
                                literal("URL", draft.address)
                            } else {
                                literal("Executable", draft.command)
                                ForEach(Array(draft.arguments.enumerated()), id: \.element.id) { index, argument in
                                    literal("Argument \(index + 1)", argument.value)
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                    }
                    let names = draft.providers.map(\.displayName).formatted()
                    Text("Add to \(names) for your user account?").fontWeight(.medium)
                    Text("This includes the main agent, coordinators, workers and future sessions, even outside Multplx.")
                    Text(draft.remote
                         ? "Only add servers you trust. The server receives data your agents send when using its tools."
                         : "Only add commands you trust. Providers can run this command with your account’s access.")
                    reloadNote(draft.providers.map(\.rawValue))
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            controls("Add server", back: true)
        case .remove(let server):
            title("Remove server")
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Remove \(server.name) from \(server.harnesses.map(\.name).formatted())?")
                        .fontWeight(.semibold)
                    Text("This removes the Multplx configuration for your user account, including sessions outside Multplx.")
                    reloadNote(server.harnesses.map(\.harness))
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            controls("Remove server")
        case .reload:
            title("Reload Codex")
            ScrollView {
                Text("Reload MCP settings for all threads on the connected Codex app server? This can start newly configured commands and contact remote servers.")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            controls("Reload Codex")
        }
    }

    private func literal(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).foregroundStyle(AstraStyle.muted).frame(width: 95, alignment: .leading)
            if value.hasPrefix("/") || value.contains("=/") {
                Text(verbatim: (value as NSString).lastPathComponent)
                WorkspacePathButton(path: value, actionLabel: "Copy \(label.lowercased())")
            } else {
                Text(verbatim: value.debugDescription).textSelection(.enabled)
            }
        }.font(.system(size: 13, design: .monospaced))
    }

    private func reloadNote(_ targets: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if targets.contains("codex") {
                note("When available, Codex reloads MCP settings for all threads on the connected app server. This can start other commands or contact remote servers.")
            }
            if targets.contains("pi") {
                note(canReloadPi ? "Pi can apply servers added in this session. Use /reload in Pi for older entries."
                    : "Compatible Pi sessions can apply new servers. Otherwise, use /reload in Pi.")
            }
            note("Running sessions may require a restart or provider approval.")
        }
    }

    private func controls(_ action: String, back: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            error
            HStack {
                Button("Cancel") { model.show(.list) }
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                if back { Button("Edit") { model.show(.add) } }
                Button(action, action: submit).buttonStyle(AstraButtonStyle(primary: true))
                    .accessibilityIdentifier("mcp-submit")
            }
        }.disabled(model.busy)
    }
}
