import SwiftUI

struct MCPSettings: View {
    let workspace: Workspace
    var navigate: ((SetupSection) -> Void)?

    var body: some View {
        if !workspace.demo, workspace.home == workspace.host.home {
            MCPSettingsPane(model: MCPSettingsModel(), host: workspace.host, navigate: navigate).id(workspace.host.home)
        } else {
            VStack(alignment: .leading, spacing: 16) {
                Text("MCPs & integrations").font(.system(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text("Connect a workspace to manage MCP servers.").foregroundStyle(AstraStyle.muted)
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

struct MCPSettingsPane: View {
    @State var model: MCPSettingsModel
    @Environment(\.scenePhase) private var phase
    @Environment(\.isEnabled) private var enabled
    private var active: Bool { enabled && phase == .active }
    let host: NativeHostStore
    var navigate: ((SetupSection) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if case .list = model.screen {
                HStack(spacing: 10) {
                    title("MCPs & integrations").lineLimit(2)
                    Spacer(minLength: 0)
                    AstraRefreshIndicator(refreshing: model.busy || (model.loading && model.index == nil),
                                          label: "Updating servers and tools")
                    AstraIconButton("Refresh servers and tools", icon: "refresh") {
                        Task {
                            if !host.isReady { await host.refresh() }
                            await model.refresh(host: host, explicit: true)
                        }
                    }.disabled(model.loading).accessibilityIdentifier("mcp-refresh")
                    Button { model.show(.add) } label: {
                        AstraLabel(model.draft.name.isEmpty ? "Add server" : "Resume draft", icon: "plus")
                    }
                        .buttonStyle(AstraButtonStyle(primary: true))
                        .fixedSize().disabled(!model.editable(host))
                        .accessibilityIdentifier("mcp-add")
                }.disabled(model.busy)
                AstraScrollView(gutter: .reserved) {
                    inventory.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                edit
            }
        }
        .onAppear { model.active = active }
        .onDisappear { model.active = false }
        .onChange(of: active) { _, value in
            model.active = value
            if value { Task { await model.checkFiles(host: host) } }
        }
        .onChange(of: MCPScope(host), initial: true) { _, _ in
            Task {
                if host.hasLiveSnapshot && !host.isReady { await host.refresh() }
                await model.synchronize(host: host)
            }
        }
        .onChange(of: model.browsing) { _, browsing in
            if browsing { Task { await model.synchronize(host: host) } }
        }
        .task(id: active && model.browsing) {
            // Local edits and changes at the provider can be silent. Check files
            // cheaply and renew at most one stale installed source per tick.
            while active && model.browsing {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                await Task { await model.checkFiles(host: host) }.value
            }
        }
        .task(id: active && model.trackingProgress) {
            while active && model.trackingProgress {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                // Let an exchange already on the shared pipe finish after dismissal.
                await Task { await model.checkProgress(host: host) }.value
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
        let rows = model.index?.rows ?? []
        let query = model.search.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = query.isEmpty ? rows : rows.filter { $0.matches(query) }
        let editable = model.editable(host)
        return VStack(alignment: .leading, spacing: 14) {
            error
            if let result = model.result {
                AstraLabel(result, icon: "circle-check").fontWeight(.medium)
            }
            if let index = model.index, !rows.isEmpty {
                note(model.inventory == nil ? "Last known integrations · Refresh to verify access" : index.counts)
            }
            if !model.discoveryStatus.isEmpty {
                note(model.discoveryStatus).accessibilityIdentifier("mcp-discovery")
            }
            ForEach(AstraStringItem.rows(model.inventory?.warnings ?? [])) { warning in
                AstraLabel(warning.text, icon: "triangle-alert").font(.system(size: 13))
            }
            if !rows.isEmpty {
                HStack {
                    AstraIcon("search").foregroundStyle(AstraStyle.muted)
                    TextField("Search integrations, providers or tools", text: $model.search)
                        .accessibilityIdentifier("mcp-search")
                    if !model.search.isEmpty {
                        AstraIconButton("Clear search", icon: "circle-x") { model.search = "" }
                    }
                }.textFieldStyle(.plain).padding(.horizontal, 10).frame(height: 36).astraCard(radius: 9)
                if visible.isEmpty { note("No matching integrations or tools.") }
                LazyVStack(spacing: 0) {
                    ForEach(visible) { row in
                        MCPServerCard(row: row, expanded: model.expandedID == row.id, busy: !editable,
                                      toggle: { model.expandedID = model.expandedID == row.id ? nil : row.id },
                                      changeCodex: { server in Task { await model.reviewCodex(server, host: host) } },
                                      remove: { model.show(.remove($0)) },
                                      agents: host.snapshot?.agents ?? [], search: query, stale: model.inventory == nil,
                                      openLibrary: { id, project in
                                          host.toolDiscovery.focus(id: id, projectID: project)
                                          navigate?(.library)
                                      }, openProviders: { navigate?(.models) },
                                      edit: { Task { await model.edit(row.server, host: host) } },
                                      retry: retryAction(for: row.server),
                                      retrying: model.discovering.contains(row.server.discoveryProvider ?? ""))
                        if row.id != visible.last?.id { Divider().padding(.horizontal, 14) }
                    }
                }.astraCard()
            } else if model.inventory != nil && !model.trackingProgress {
                VStack(spacing: 8) {
                    AstraIcon("server", size: 28)
                    Text("No integrations found").fontWeight(.semibold)
                    note("Connect a provider in Models & accounts or add an MCP server.")
                }.frame(maxWidth: .infinity).padding(24).astraCard()
            }
        }
    }

    private func retryAction(for server: MCPInventory.Server) -> (() -> Void)? {
        guard let provider = server.discoveryProvider,
              host.snapshot?.providers.contains(where: {
                  $0.id == provider && $0.state == "connected" && $0.account?.isEmpty == false
              }) == true else { return nil }
        return { model.retryDiscovery(server, host: host) }
    }

    @ViewBuilder private var edit: some View {
        switch model.screen {
        case .list: EmptyView()
        case .add:
            title(model.draft.editing == nil ? "Add MCP server" : "Edit MCP server")
            AstraScrollView { MCPServerForm(draft: $model.draft).disabled(model.busy) }
            controls("Review", reviewing: true)
        case .confirmLocal(let review):
            title("Review server")
            AstraScrollView { libraryReview(review) }
            controls(review.editing == nil ? "Add server" : "Save changes", back: true,
                     disabled: review.requiresApproval && !model.approveEnvironment)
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
                            } else if case .path(_, let path) = ToolArgument(draft.command) {
                                note(WorkspaceLocation.pathLabel(path) + " · Local command")
                            } else {
                                note("Local command · Check the executable in Edit")
                            }
                        }
                        if !draft.remote, case .path(_, let path) = ToolArgument(draft.command) {
                            WorkspacePathButton(path: path, actionLabel: "Copy executable path", showsReviewButton: true)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(16).astraCard()
                    if draft.remote || !draft.arguments.isEmpty {
                        DisclosureGroup(draft.remote ? "Review URL" : "Review command and arguments") {
                            VStack(alignment: .leading, spacing: 8) {
                                if draft.remote {
                                    Text(verbatim: draft.address).textSelection(.enabled)
                                } else {
                                    ToolArguments(values: draft.arguments.map(\.value))
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                        }
                    }
                    let names = draft.providers.map(\.displayName).formatted()
                    if let previous = draft.editing {
                        Text("Previous providers · \(previous.harnesses.map(\.name).formatted())")
                        Text("Save the new configuration for \(names)?").fontWeight(.medium)
                        if previous.codexEnabled == true || draft.targets.contains(.codex) {
                            Text("This server will be off in new Codex sessions until you enable it again.")
                        }
                    } else {
                        Text("Add to \(names) for this workspace?").fontWeight(.medium)
                    }
                    if draft.editing == nil && draft.targets.contains(.codex) {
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
            controls(draft.editing == nil ? "Add server" : "Save changes", back: true)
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
                            if let url = review.url { ToolEndpoint(address: url) }
                            if let command = review.command {
                                ToolCommandSummary(command: command, arguments: review.args ?? [])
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
                    Text("This removes the workspace settings. Your CLI configuration stays in place.")
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            controls("Remove server")
        }
    }

    private func libraryReview(_ review: MCPLocalReview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            AstraLabel(review.server.name, icon: "square-terminal").font(.headline)
            Text("Tool library · This workspace only")
            Text(LibraryAudience.names(review.choice.providers)).fontWeight(.medium)
            Text(LibraryAudience.names(review.choice.roles)).foregroundStyle(AstraStyle.muted)
            LibraryDetails(item: review.item)
            if review.editing != nil {
                Text("Saving stops the previous command and clears its credential bindings.")
            }
            if let chat = review.choice.conversationID {
                let name = host.snapshot?.agents.first { $0.id == chat }?.name
                Text("Only this chat · \(name ?? "No longer listed")")
            }
            if review.choice.enabled {
                Text(review.choice.autostart ? "Start now and when Multplx opens" : "Start on demand")
                    .fontWeight(.medium)
            } else {
                Text("Save disabled · Enable later in Tool library").fontWeight(.medium)
            }
            Text("This command runs with your Mac account’s access. Agents need Full Access. Provider and organization rules still apply.")
            if review.requiresApproval {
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
