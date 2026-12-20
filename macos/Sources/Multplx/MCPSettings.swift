import SwiftUI

struct MCPSettings: View {
    let workspace: Workspace

    var body: some View {
        if !workspace.demo, workspace.home == workspace.host.home {
            MCPSettingsPane(model: MCPSettingsModel(), host: workspace.host).id(workspace.host.home)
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
    let host: NativeHostStore

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if case .list = model.screen {
                HStack(spacing: 10) {
                    title("MCP tools")
                    Spacer(minLength: 0)
                    if model.busy { ProgressView().controlSize(.small) }
                    AstraIconButton("Refresh servers and tools", icon: "refresh") {
                        Task {
                            if !host.isReady { await host.refresh() }
                            await model.refresh(host: host)
                        }
                    }.accessibilityIdentifier("mcp-refresh")
                    Button { model.show(.add) } label: {
                        AstraLabel(model.draft.name.isEmpty ? "Add server" : "Resume draft", icon: "plus")
                    }
                        .buttonStyle(AstraButtonStyle(primary: true))
                        .disabled(model.target == nil || model.target != ExtensionSettings.current(host))
                        .accessibilityIdentifier("mcp-add")
                }.disabled(model.busy)
                AstraScrollView { inventory.frame(maxWidth: .infinity, alignment: .leading) }
            } else {
                edit
            }
        }
        .task(id: host.snapshot?.main?.target) {
            if host.hasLiveSnapshot && !host.isReady { await host.refresh() }
            guard !Task.isCancelled else { return }
            if case .list = model.screen {
                await model.refresh(host: host)
            } else if model.target != ExtensionSettings.current(host) {
                await model.refresh(host: host)
            }
        }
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
        let rows = model.inventory?.rows ?? []
        let visible = rows.indices.filter { rows[$0].matches(model.search) }
        return VStack(alignment: .leading, spacing: 14) {
            error
            if let result = model.result {
                AstraLabel(result, icon: "circle-check").fontWeight(.medium)
            }
            if model.inventory != nil {
                note("Private profiles · Changes apply to new sessions.")
            }
            ForEach(model.inventory?.warnings ?? [], id: \.self) { warning in
                AstraLabel(warning, icon: "triangle-alert").font(.system(size: 13))
            }
            if !rows.isEmpty {
                HStack {
                    AstraIcon("search").foregroundStyle(AstraStyle.muted)
                    TextField("Search servers or tools", text: $model.search)
                        .accessibilityIdentifier("mcp-search")
                    if !model.search.isEmpty {
                        AstraIconButton("Clear search", icon: "circle-x") { model.search = "" }
                    }
                }.textFieldStyle(.plain).padding(.horizontal, 10).frame(height: 36).astraCard(radius: 9)
                if visible.isEmpty { note("No matching servers or tools.") }
                LazyVStack(spacing: 0) {
                    ForEach(visible, id: \.self) { index in
                        let row = rows[index]
                        MCPServerCard(row: row, expanded: model.expanded == index, busy: model.busy) {
                            model.expanded = model.expanded == index ? nil : index
                        } changeCodex: { server in
                            Task { await model.reviewCodex(server, host: host) }
                        } remove: { server in model.show(.remove(server)) }
                        if index != visible.last { Divider().padding(.horizontal, 14) }
                    }
                }.astraCard()
            } else if model.inventory != nil {
                VStack(spacing: 8) {
                    AstraIcon("server", size: 28)
                    Text("No private servers found").fontWeight(.semibold)
                    note("Open Tool library to manage local commands, credentials and startup.")
                }.frame(maxWidth: .infinity).padding(24).astraCard()
            }
        }
    }

    @ViewBuilder private var edit: some View {
        switch model.screen {
        case .list: EmptyView()
        case .add:
            title("Add MCP server")
            AstraScrollView { MCPServerForm(draft: $model.draft).disabled(model.busy) }
            controls("Review", reviewing: true)
        case .confirmLocal(let review):
            title("Review server")
            AstraScrollView { libraryReview(review) }
            controls("Add server", back: true, disabled: review.item.requiresApproval && !model.approveEnvironment)
        case .confirmAdd(let draft):
            // SwiftUI may still render disclosure rows after the editable draft has been cleared.
            // Render and submit the same immutable snapshot, including repeated argument values.
            title("Review server")
            AstraScrollView {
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
                    Text("Add to \(names) for this workspace?").fontWeight(.medium)
                    if draft.targets.contains(.codex) {
                        Text(draft.enableCodex
                             ? "Codex can start this server in new sessions."
                             : "The server will remain off in Codex.")
                            .fontWeight(.medium)
                    }
                    MCPConfigurationNote(draft: draft)
                    AstraLabel(draft.remote
                               ? "Only add trusted servers. They receive data agents send when using tools."
                               : "Only add trusted commands. They can run with your account’s access.",
                               icon: "shield-check")
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            controls("Add server", back: true)
        case .changeCodex(let server, let review):
            let disabling = server.codexEnabled == true
            title(disabling ? "Disable in Codex" : "Enable in Codex")
            AstraScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(verbatim: server.name).fontWeight(.semibold)
                    if disabling {
                        Text("New Codex sessions in this workspace won’t start the server. Existing sessions may keep using it.")
                    } else {
                        Text(server.transport == "stdio"
                             ? "New Codex sessions can start this local program with your account’s access."
                             : "New Codex sessions can contact this server and send it data when using its tools.")
                        if let review {
                            if let url = review.url { literal("URL", url) }
                            if let command = review.command {
                                Text("Executable").foregroundStyle(AstraStyle.muted)
                                Text(verbatim: command).textSelection(.enabled).font(.system(.callout, design: .monospaced))
                            }
                            ForEach(Array((review.args ?? []).enumerated()), id: \.offset) { index, value in
                                literal("Argument \(index + 1)", value)
                            }
                            if let digest = review.digest {
                                AstraDisclosure("Executable SHA-256") {
                                    Text(verbatim: digest).textSelection(.enabled).font(.system(.callout, design: .monospaced))
                                }
                            }
                        }
                        Text("Enable only trusted servers. This applies to this workspace.")
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            controls(disabling ? "Disable in Codex" : "Enable in Codex")
        case .remove(let server):
            title("Remove server")
            AstraScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Remove \(server.name) from \(server.harnesses.map(\.name).formatted())?")
                        .fontWeight(.semibold)
                    Text("This deletes the saved settings from this workspace’s private provider profiles.")
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            controls("Remove server")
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

    private func libraryReview(_ review: MCPLocalReview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            AstraLabel(review.server.name, icon: "square-terminal").font(.headline)
            Text("Tool library · This workspace only")
            Text(LibraryAudience.names(review.choice.providers)).fontWeight(.medium)
            Text(LibraryAudience.names(review.choice.roles)).foregroundStyle(AstraStyle.muted)
            LibraryDetails(item: review.item)
            Text(review.choice.autostart ? "Start now and when Multplx opens" : "Start on demand")
                .fontWeight(.medium)
            Text("This command runs with your Mac account’s access. Agents need Full Access and each tool call needs approval.")
            if review.item.requiresApproval {
                Toggle(review.item.approvalLabel, isOn: $model.approveEnvironment)
                    .toggleStyle(.checkbox).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("mcp-allow-environment")
                note("Multplx uses the named variables from its environment when available. Open Tool library after saving to supply missing values for this server.")
            }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading).astraCard().disabled(model.busy)
    }

    private func controls(_ action: String, back: Bool = false, reviewing: Bool = false, disabled: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            error
            HStack {
                Button("Cancel") { model.show(.list) }
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                if back { Button("Edit") { model.show(.add) } }
                Button(action) {
                    if reviewing && model.draft.usesLibrary { Task { await model.reviewLocal(host: host) } }
                    else if reviewing { model.review() }
                    else { Task { await model.confirm(host: host) } }
                }.buttonStyle(AstraButtonStyle(primary: true))
                    .id(action).disabled(disabled)
                    .accessibilityIdentifier("mcp-submit")
            }
        }.disabled(model.busy)
    }
}
