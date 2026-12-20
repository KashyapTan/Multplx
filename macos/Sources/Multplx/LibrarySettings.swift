import SwiftUI

struct LibraryInvitation: View {
    let workspace: Workspace

    var body: some View {
        HStack(spacing: 8) {
            AstraIcon("library", size: 18)
            ViewThatFits(in: .horizontal) {
                Text("Find skills and MCP servers from your other apps").fixedSize()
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
    @State var model = LibraryModel()
    private var host: NativeHostStore { workspace.host }
    private var projects: [NativeProject] { host.snapshot?.projects ?? [] }
    private var ready: Bool { !workspace.demo && workspace.home == host.home }
    private var editable: Bool { !model.busy && model.target != nil && model.target == ExtensionSettings.current(host) }

    var body: some View {
        if ready {
            VStack(alignment: .leading, spacing: 12) {
                header
                if let item = model.removing {
                    removal(item)
                } else if model.reviewing {
                    review
                } else {
                    browse
                }
            }
            .frame(maxWidth: RuntimeSetup.optionsWidth, maxHeight: .infinity, alignment: .topLeading)
            .frame(maxWidth: .infinity)
            .task(id: host.snapshot?.main?.target) {
                // Don't cancel a settings exchange already on the host pipe.
                rescan()
            }
        } else {
            Text("Connect a workspace to browse tools.").foregroundStyle(AstraStyle.muted)
        }
    }

    private func rescan() {
        let project = projects.first { $0.id == model.projectID }?.id
        Task { await model.scan(host: host, project: project) }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text(model.reviewing ? "Review tools" : model.removing != nil ? "Remove tool?" : "Skills and MCP")
                .font(.system(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if model.reviewing {
                AstraInfoButton("About tool access") {
                    Text("Original files stay in place. Use the access summary to change destinations and roles.")
                    if model.serverPermissions != nil {
                        Text("Agents can start servers to list tools on demand. Approve each tool call in Inbox.")
                    }
                    if model.review.contains(where: { $0.choice.providers.contains("cursor") }) {
                        Text("Cursor’s private profile can load project skills, organization policies and team hooks.")
                    }
                }
            }
            if model.removing == nil && !model.reviewing {
                AstraInfoButton("About local scans") {
                    Text("Multplx checks Codex, Claude Code, Cursor Agent and shared folders on this Mac. Scanning never starts tools or connects to servers.")
                    if !projects.isEmpty {
                        Text("Choose a project to include its tools. They stay in that project.")
                    }
                }
            }
            Spacer(minLength: 0)
            if model.busy { ProgressView().controlSize(.small) }
            if model.removing == nil && !model.reviewing {
                Group {
                    if model.error != nil {
                        Button(action: rescan) { AstraLabel("Rescan", icon: "refresh") }
                    } else {
                        AstraIconButton("Rescan local tools", icon: "refresh") { rescan() }
                    }
                }.disabled(model.busy).fixedSize().accessibilityIdentifier("library-scan")
            }
        }
    }

    private var browse: some View {
        let items = model.visible
        return VStack(alignment: .leading, spacing: 10) {
            if let error = model.error {
                AstraLabel(error, icon: "circle-alert").textSelection(.enabled)
                    .accessibilityIdentifier("library-error")
            } else if let result = model.result {
                AstraLabel(result, icon: "circle-check").accessibilityIdentifier("library-result")
            }
            if let catalog = model.catalog {
                filters(catalog)
                AstraScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(catalog.warnings.indices, id: \.self) { index in
                            AstraLabel(catalog.warnings[index], icon: "circle-alert").font(.callout)
                        }
                        if items.isEmpty {
                            empty(catalog.items.isEmpty)
                        } else {
                            selection
                            group("In Multplx", items.filter(\.imported))
                            group("Found locally", items.filter { !$0.imported })
                        }
                    }.padding(.trailing, 4)
                }.scrollBounceBehavior(.basedOnSize)
            } else if model.busy {
                Text("Scanning local tools…").foregroundStyle(AstraStyle.muted)
            }
            footer
        }
    }

    private func filters(_ catalog: LibraryCatalog) -> some View {
        let sources = Set(catalog.items.map(\.source)).sorted()
        return ViewThatFits(in: .horizontal) {
            HStack {
                search.frame(minWidth: 130)
                sourceControls(sources).fixedSize()
            }
            VStack(alignment: .leading) {
                search
                sourceControls(sources)
            }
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
            Text(unfiltered ? "No local tools found" : "No matching tools").fontWeight(.medium)
            Text(unfiltered ? "Add a skill or server in your CLI, then rescan." : "Try another source or search term.")
                .font(.callout).foregroundStyle(AstraStyle.muted)
        }.padding(22).frame(maxWidth: .infinity).astraCard()
    }

    private var selection: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                selectAll(compact: false).fixedSize()
                Spacer(minLength: 0)
                audience.fixedSize()
            }
            HStack {
                selectAll(compact: true)
                Spacer(minLength: 0)
                audience
            }
        }.disabled(!editable)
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
        .disabled(!model.visible.contains { !$0.imported && !model.audience.destinations.isDisjoint(with: $0.compatible) })
        .accessibilityIdentifier("library-select-all")
        .help("Select compatible new items matching this search. Disabled items stay off.")
    }

    @ViewBuilder private func group(_ title: String, _ items: [LibraryItem]) -> some View {
        if !items.isEmpty {
            Text("\(title) · \(items.count)").font(.callout.weight(.medium))
                .foregroundStyle(AstraStyle.muted).padding(.top, 4).accessibilityAddTraits(.isHeader)
            ForEach(items) { item in
                LibraryRow(workspace: workspace, model: model, item: item, scope: scope(item), rescan: rescan)
                    .disabled(!editable)
            }
        }
    }

    private func scope(_ item: LibraryItem) -> String {
        guard let id = item.projectID else { return "Workspace" }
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
                    Button("Clear") { model.back(clear: true) }.accessibilityIdentifier("library-clear")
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
                    Button(entries.allSatisfy { !$0.item.imported } ? "Add" : "Apply") {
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
            Text("\(LibraryAudience.label(item.source)) · \(scope(item)) · \(choice.enabled ? "Enable" : "Keep off")")
            if let audience = model.selected[item.id] {
                let menus = LibraryMenus(audience: audience, item: item) { model.customize($0, item: item) }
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
            if choice.enabled && item.kind == "mcp" {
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

    private func removal(_ item: LibraryItem) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if item.source == "multplx" {
                Text("Remove \(item.name) from Multplx? This deletes its server settings.")
            } else {
                Text("Remove the Multplx copy of \(item.name)? The original stays in \(LibraryAudience.label(item.source)) and may appear in future scans.")
            }
            if !item.environment.isEmpty || item.serviceAuth == "connected" {
                Text("Multplx clears this server’s saved credentials and file links. Original files stay on your Mac.")
                    .foregroundStyle(AstraStyle.muted)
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
