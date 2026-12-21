import SwiftUI

struct LibraryInvitation: View {
    let workspace: Workspace

    var body: some View {
        HStack(spacing: 8) {
            AstraIcon("library", size: 18)
            ViewThatFits(in: .horizontal) {
                Text("Find tools from your providers and this Mac").fixedSize()
                Text("Skills and MCP").fontWeight(.medium)
            }
            Spacer(minLength: 0)
            Button("Skip") { workspace.finishLibraryOffer(open: false) }
                .buttonStyle(.plain).fixedSize().accessibilityIdentifier("library-skip")
            Button("Browse") { workspace.finishLibraryOffer(open: true) }
                .buttonStyle(AstraButtonStyle(primary: true)).fixedSize()
                .accessibilityLabel("Browse local skills and MCP servers")
                .accessibilityIdentifier("library-invite")
        }
        .font(.system(size: 13)).padding(.horizontal, 14).padding(.vertical, 9)
        .frame(maxWidth: 764).astraCard().padding(.horizontal, 16)
    }
}

struct LibrarySettings: View {
    let workspace: Workspace
    var navigate: ((SetupSection) -> Void)?
    @State var model = LibraryModel()
    private var host: NativeHostStore { workspace.host }
    private var projects: [NativeProject] { host.snapshot?.projects ?? [] }
    private var ready: Bool { !workspace.demo && workspace.home == host.home }
    private var editable: Bool { !model.busy && model.target != nil && model.target == ExtensionSettings.current(host) }

    var body: some View {
        if ready {
            VStack(alignment: .leading, spacing: 12) {
                header
                if let context = model.context, context != LibraryContext(host) {
                    Text("Refreshing provider tools…")
                } else if !model.removals.isEmpty {
                    removal(model.removals)
                } else if model.reviewing {
                    review
                } else {
                    GeometryReader { bounds in browse(width: bounds.size.width) }
                }
            }
            .frame(maxWidth: RuntimeSetup.optionsWidth, maxHeight: .infinity, alignment: .topLeading)
            .frame(maxWidth: .infinity)
            .task(id: LibraryContext(host)) {
                // Don't cancel a settings exchange already on the host pipe.
                rescan(force: false)
            }
            .onChange(of: host.snapshot?.applicationRevision) { _, _ in
                guard !model.busy, !model.refreshing, !model.reviewing, model.removals.isEmpty else { return }
                Task { await model.scan(host: host, project: model.projectID) }
            }
        } else {
            Text("Connect a workspace to browse tools.").foregroundStyle(AstraStyle.muted)
        }
    }

    private func rescan(force: Bool = true) {
        let project = projects.first { $0.id == model.projectID }?.id
        Task {
            await model.scan(host: host, project: project)
            await model.discover(host: host, force: force)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text(model.reviewing ? "Review tools" : !model.removals.isEmpty ? "Remove tools?" : "Tool library")
                .font(.system(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if model.reviewing {
                AstraInfoButton("About tool access") {
                    Text("Original files stay in place. Use the access summary to change destinations and roles.")
                    if model.serverPermissions != nil {
                        Text("Agents can start servers to list tools on demand. Approve each tool call in Inbox.")
                    }
                    if model.review.contains(where: { $0.choice.providers.contains("cursor") }) {
                        Text("Cursor can also load native project skills, organization policies and team hooks.")
                    }
                }
            }
            if model.removals.isEmpty && !model.reviewing {
                AstraInfoButton("About tool discovery") {
                    Text("Browse connected accounts and local folders. Provider discovery can contact services and start configured servers. It grants no additional permissions.")
                    if !projects.isEmpty {
                        Text("Choose a project to include its tools. They stay in that project.")
                    }
                }
            }
            Spacer(minLength: 0)
            if model.busy || model.refreshing { ProgressView().controlSize(.small) }
            if let navigate, model.removals.isEmpty && !model.reviewing {
                Menu {
                    Button("Add a skill…") { navigate(.skills) }
                    Button("Add an MCP server…") { navigate(.mcp) }
                    Button("Manage accounts…") { navigate(.models) }
                } label: { AstraIcon("plus") }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Add tools")
                .accessibilityIdentifier("library-manual")
            }
            if model.removals.isEmpty && !model.reviewing {
                Group {
                    if model.error != nil {
                        Button(action: { rescan() }) { AstraLabel("Rescan", icon: "refresh") }
                    } else {
                        AstraIconButton("Refresh providers and local tools", icon: "refresh") { rescan() }
                    }
                }.disabled(model.busy || model.refreshing).fixedSize().accessibilityIdentifier("library-scan")
            }
        }
    }

    private func browse(width: CGFloat) -> some View {
        let items = model.pageItems
        return VStack(alignment: .leading, spacing: 10) {
            if let error = model.error {
                AstraLabel(error, icon: "circle-alert").textSelection(.enabled)
                    .accessibilityIdentifier("library-error")
            } else if let result = model.result {
                AstraLabel(result, icon: "circle-check").accessibilityIdentifier("library-result")
            }
            if let catalog = model.catalog {
                filters(narrow: width < (projects.isEmpty ? 380 : 620))
                if host.snapshot?.providers.contains(where: {
                    $0.id == "codex" && $0.state == "connected" && $0.account?.isEmpty == false
                }) == true {
                    directoryControls(catalog)
                }
                if model.matches.pages > 1 { pageControls }
                AstraScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if let notice = model.discoveryNotice {
                            AstraLabel(notice, icon: "circle-alert").font(.callout)
                            if let navigate { Button("Models & accounts…") { navigate(.models) } }
                        }
                        ForEach(catalog.warnings.indices, id: \.self) { index in
                            ToolNotice(message: catalog.warnings[index]).font(.callout)
                        }
                        if model.searching {
                            ProgressView("Searching tools…")
                        } else if items.isEmpty {
                            empty(catalog.items.isEmpty)
                        } else {
                            selection
                            ForEach(LibrarySection.allCases, id: \.self) { section in
                                group(section.rawValue, items.filter { $0.section == section })
                            }
                        }
                    }.padding(.trailing, 4)
                }.scrollBounceBehavior(.basedOnSize).id(model.page)
            } else if model.busy {
                Text("Finding tools…").foregroundStyle(AstraStyle.muted)
            }
            footer
        }
    }

    private func directoryControls(_ catalog: LibraryCatalog) -> some View {
        let status = model.refreshingDirectory ? "Loading full directory…" :
            model.refreshing ? "Checking installed tools…" : catalog.directoryStatus(provider: "codex")
        let title = catalog.nativeCatalogObservedAt?["codex"] == nil ? "Load full directory" : "Refresh full directory"
        let label = Text("Codex · \(status)").foregroundStyle(AstraStyle.muted)
            .accessibilityIdentifier("library-catalog-mode")
        let action = Button(title) {
            Task { await model.discover(host: host, force: true, provider: "codex", full: true) }
        }
        .disabled(!editable || model.refreshing)
        .accessibilityIdentifier("library-full-catalog")
        .help("Ask Codex for its complete app directory. This can take longer. You can keep browsing.")
        return ViewThatFits(in: .horizontal) {
            HStack { label.fixedSize(); Spacer(minLength: 0); action.fixedSize() }
            VStack(alignment: .leading, spacing: 4) { label; action }
        }.font(.callout)
    }

    private var pageControls: some View {
        let total = model.matches.rows.count
        let start = model.page * LibraryResults.pageSize
        return HStack(spacing: 6) {
            Text("\(start + 1)–\(min(total, start + LibraryResults.pageSize)) of \(total)").monospacedDigit()
            Spacer(minLength: 0)
            Button("Select page") { model.selectPage() }
                .disabled(!model.pageItems.contains { $0.imported || !$0.compatible.isEmpty })
                .accessibilityIdentifier("library-select-page")
            Button { model.page -= 1 } label: { Image(systemName: "chevron.left") }
                .disabled(model.page == 0).accessibilityLabel("Previous page")
                .accessibilityIdentifier("library-previous-page")
            Button { model.page += 1 } label: { Image(systemName: "chevron.right") }
                .disabled(model.page + 1 >= model.matches.pages).accessibilityLabel("Next page")
                .accessibilityIdentifier("library-next-page")
        }.font(.callout).disabled(!editable)
    }

    private func filters(narrow: Bool) -> some View {
        // A growing query can change the field’s ideal width. Keep one field
        // and its AppKit editor mounted when the controls wrap.
        let layout = narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                            : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            HStack {
                search.frame(minWidth: 130, maxWidth: .infinity)
                LibraryFilterMenu(model: model)
            }
            sourceControls(model.index.sources).fixedSize(horizontal: !narrow, vertical: true)
        }
    }

    private var search: some View {
        @Bindable var model = model
        return HStack(spacing: 8) {
            AstraIcon("search", size: 14)
            TextField("Search tools", text: $model.query).textFieldStyle(.plain).accessibilityIdentifier("library-search")
            if !model.query.isEmpty {
                AstraIconButton("Clear search", icon: "circle-x") { model.query = "" }
            }
        }.padding(.horizontal, 11).frame(height: 32).astraCard()
    }

    private func sourceControls(_ sources: [String]) -> some View {
        @Bindable var model = model
        return HStack {
            Picker("Source", selection: $model.source) {
                Text("All sources").tag("")
                ForEach(sources, id: \.self) { Text(LibraryAudience.label($0)).tag($0) }
            }.labelsHidden().accessibilityIdentifier("library-source")
            if !projects.isEmpty {
                Picker("Include project", selection: Binding(get: { model.projectID }, set: { project in
                    Task { await model.scan(host: host, project: project) }
                })) {
                    Text("Workspace").tag(String?.none)
                    ForEach(projects) { Text($0.label(in: projects)).tag(Optional($0.id)) }
                }.labelsHidden().frame(maxWidth: 190)
                    .accessibilityIdentifier("library-project")
                    .help("Scan a project in addition to your personal folders. Project tools stay in that project.")
                if let project = projects.first(where: { $0.id == model.projectID }) {
                    WorkspacePathButton(path: project.path, actionLabel: "Copy project path")
                }
            }
        }
    }

    private func empty(_ unfiltered: Bool) -> some View {
        VStack(spacing: 8) {
            AstraIcon("library", size: 26)
            Text(unfiltered ? "No tools found" : "No matching tools").fontWeight(.medium)
            if unfiltered {
                Text("Connect a provider or add a skill or MCP server.").foregroundStyle(AstraStyle.muted)
                if let navigate { Button("Models & accounts…") { navigate(.models) } }
            } else {
                Button("Clear search and filters") { model.query = ""; model.source = ""; model.filters = LibraryFilters() }
            }
        }.padding(22).frame(maxWidth: .infinity).astraCard()
    }

    private var selection: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                selectVisible
                selectAll(compact: false).fixedSize()
                Spacer(minLength: 0)
                audience.fixedSize()
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack { selectVisible; selectAll(compact: true) }
                audience
            }
        }.disabled(!editable)
    }

    private var selectVisible: some View {
        Button("Select all") { model.selectAll() }
            .disabled(model.matches.selectable.isEmpty)
            .accessibilityIdentifier("library-select-visible")
            .help("Select all reviewable tools and saved assignments matching these filters.")
    }

    private var audience: some View {
        LibraryMenus(audience: model.audience) { model.customize($0) }
    }

    private func selectAll(compact: Bool) -> some View {
        Group {
            if compact {
                AstraIconButton("Select all compatible tools", icon: "list-checks") { model.selectCompatible() }
            } else {
                Button("Select all compatible") { model.selectCompatible() }
            }
        }
        .disabled(model.audience.destinations.isDisjoint(with: model.matches.compatibleProviders))
        .accessibilityIdentifier("library-select-all")
        .help("Select compatible new items matching this search. Disabled items stay off.")
    }

    @ViewBuilder private func group(_ title: String, _ items: [LibraryItem]) -> some View {
        if !items.isEmpty {
            Text("\(title) · \(items.count)").font(.callout.weight(.medium))
                .foregroundStyle(AstraStyle.muted).padding(.top, 4).accessibilityAddTraits(.isHeader)
            ForEach(items) { item in
                LibraryRow(workspace: workspace, model: model, item: item, scope: scope(item), rescan: { rescan() }, navigate: navigate)
                    .disabled(!editable)
            }
        }
    }

    private func scope(_ item: LibraryItem) -> String {
        let scopeID = item.native == nil ? item.projectID : model.projectID
        guard let id = scopeID else { return "Workspace" }
        return (projects.first(where: { $0.id == id })?.label(in: projects) ?? "Project") + " only"
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let issue = model.issue { Text(issue).font(.callout) }
            HStack {
                if model.selected.isEmpty {
                    HistoryImportButton(workspace: workspace)
                } else {
                    Text("\(model.selected.count) selected").monospacedDigit()
                }
                Spacer(minLength: 0)
                if !model.selected.isEmpty {
                    if model.review.contains(where: { $0.item.imported }) {
                        AstraIconButton("Remove selected assignments", icon: "trash") { model.removingSelection = true }
                            .accessibilityIdentifier("library-remove-selected").disabled(!editable)
                    }
                    Button("Deselect all") { model.back(clear: true) }.accessibilityIdentifier("library-clear")
                }
                Button("Review") { model.beginReview() }.buttonStyle(AstraButtonStyle(primary: true))
                    .disabled(!editable || model.issue != nil || model.selected.isEmpty)
                    .accessibilityIdentifier("library-review")
            }
        }
    }

    private var review: some View {
        let entries = model.review
        let common = model.commonAccess
        return ScrollViewReader { reader in
            VStack(alignment: .leading, spacing: 12) {
                AstraScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if let common {
                            AstraDisclosure(common.accessSummary) {
                                accessDetails(common)
                            }.accessibilityIdentifier("library-common-access")
                        }
                        if let notice = model.serverPermissions {
                            AstraLabel(notice, icon: "shield-check")
                        }
                        ForEach(entries, id: \.item.id) { item, choice in
                            reviewCard(item, choice: choice, shared: common != nil)
                                .id(item.id)
                        }
                    }.font(.callout).padding(.trailing, 4)
                }
                if let issue = model.issue {
                    Text(issue).font(.callout)
                } else if let pending = model.pendingApproval {
                    Button("Review permissions for \(pending.name)") {
                        reader.scrollTo(pending.id, anchor: .bottom)
                    }.buttonStyle(.link)
                }
                HStack {
                    Button(model.directReview ? "Cancel" : "Back") { model.back() }
                        .accessibilityIdentifier("library-cancel")
                    Spacer()
                    Button(entries.allSatisfy { !$0.item.imported && $0.item.native == nil } ? "Add" : "Apply") {
                        Task { await model.apply(host: host) }
                    }.buttonStyle(AstraButtonStyle(primary: true)).disabled(!model.canApply)
                        .accessibilityIdentifier("library-apply")
                }
            }
        }.disabled(!editable)
    }

    private func reviewCard(_ item: LibraryItem, choice: LibraryChoice, shared: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            AstraLabel(item.name, icon: item.kind == "mcp" ? "server" : "skill").font(.headline)
            if let native = item.native {
                Text("\(item.originLabel) · \(model.projectID == nil ? "Workspace" : "Project only") · \(native.status)")
                if let notice = item.replacementNotice(choice, project: model.projectID) {
                    Text(verbatim: notice)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("library-replacement-" + item.name)
                }
                if native.excludable == true {
                    Toggle("Exclude on future turns for the selected agents", isOn: Binding(
                        get: { model.exclusions.contains(item.id) },
                        set: { if $0 { model.exclusions.insert(item.id) } else { model.exclusions.remove(item.id) } }
                    )).toggleStyle(.checkbox).accessibilityIdentifier("library-exclude-" + item.name)
                } else {
                    Text("Assign in Multplx").foregroundStyle(AstraStyle.muted)
                }
            } else {
                Text("\(LibraryAudience.label(item.source)) · \(scope(item)) · \(choice.enabled ? "Enable" : "Keep off")")
            }
            if let audience = model.selected[item.id] {
                let menus = LibraryMenus(audience: audience, item: item) { model.customize($0, item: item) }
                LibraryRecipient(item: item, model: model, agents: host.snapshot?.agents ?? [])
                if choice.providers.isEmpty || choice.roles.isEmpty {
                    menus
                } else {
                    AstraDisclosure(shared ? "Change access" : choice.accessSummary) {
                        if !shared { accessDetails(choice) }
                        menus
                    }
                }
            }
            LibraryDetails(item: item)
            if choice.enabled && item.kind == "mcp" && item.native == nil {
                serverOptions(item)
            }
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading).astraCard()
    }

    @ViewBuilder private func serverOptions(_ item: LibraryItem) -> some View {
        if item.savedEnabled && (!item.environment.isEmpty || item.serviceAuth == "connected") {
            Text("Applying changes clears this server’s saved credentials and file links. Original files stay on your Mac.")
                .foregroundStyle(AstraStyle.muted)
        }
        if let path = item.envFile {
            LibraryFileApproval(item: item, path: path, model: model)
        }
        if item.requiresApproval {
            Toggle(item.approvalLabel, isOn: Binding(
                get: { model.approvals.contains(item.id) },
                set: { if $0 { model.approvals.insert(item.id) } else { model.approvals.remove(item.id) } }
            )).toggleStyle(.checkbox).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("library-environment-" + item.name)
            if !item.environment.isEmpty {
                Text("After saving, enter missing values or link a file for each one.")
                    .foregroundStyle(AstraStyle.muted)
            }
        }
        if item.allowsAutostart {
            Toggle("Start now and when Multplx opens", isOn: Binding(
                get: { model.startup.contains(item.id) },
                set: { if $0 { model.startup.insert(item.id) } else { model.startup.remove(item.id) } }
            )).toggleStyle(.checkbox).fixedSize(horizontal: false, vertical: true)
                .help("Leave off to start only when an agent needs the server")
                .accessibilityLabel("Start \(item.name) now and when Multplx opens")
                .accessibilityIdentifier("library-autostart-" + item.name)
            Text("Runs as you. Leave off to start on demand.")
                .foregroundStyle(AstraStyle.muted)
        } else if item.isLocal {
            Text("Runs as you on demand.").foregroundStyle(AstraStyle.muted)
        }
    }

    @ViewBuilder private func accessDetails(_ choice: LibraryChoice) -> some View {
        Text("For \(LibraryAudience.names(choice.providers))").fontWeight(.medium)
        Text(LibraryAudience.names(choice.roles)).foregroundStyle(AstraStyle.muted)
    }

    private func removal(_ items: [LibraryItem]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Remove these assignments from Multplx? Original files, provider integrations and CLI settings stay in place.")
            if items.contains(where: { $0.source == "multplx" }) {
                Text("This also deletes the selected servers created in this workspace.")
            }
            if items.contains(where: { !$0.environment.isEmpty || $0.serviceAuth == "connected" }) {
                Text("Multplx clears saved server credentials and file links.").foregroundStyle(AstraStyle.muted)
            }
            if model.projectID != nil && items.contains(where: { $0.native != nil }) {
                Text("Removing a project override restores the workspace assignment.")
            }
            AstraScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(items) { item in
                        Text("\(item.name) · \(item.originLabel) · \(scope(item))")
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Cancel") { model.back() }.accessibilityIdentifier("library-cancel")
                Spacer()
                Button("Remove", role: .destructive) { Task { await model.remove(host: host) } }
                    .buttonStyle(AstraButtonStyle(primary: true)).accessibilityIdentifier("library-confirm-remove")
            }
        }.padding(14).astraCard().disabled(!editable)
    }
}
