import SwiftUI

struct LibraryMenus: View {
    let audience: LibraryAudience
    var item: LibraryItem?
    let update: (LibraryAudience) -> Void

    // Bulk review checks only choices common to every selected tool.
    // Selecting a partial choice adds it to all, preserving the other choices.
    static func options(_ keys: [String], all: String, id: String, selected: Set<String>, providers: Bool,
                        change: @escaping (String?, Bool) -> Void) -> [AstraMenuItem] {
        let reset = AstraMenuItem(all, id: id + "-all") { change(nil, true) }
        return [reset, .separator] + keys.map { key in
            let checked = selected.contains(key)
            return AstraMenuItem(LibraryAudience.label(key), product: providers ? ProviderProduct(source: key) : nil,
                                 selected: checked, id: id + "-" + key) {
                change(key, !checked)
            }
        }
    }

    var body: some View {
        HStack(spacing: 14) {
            choices("Destinations", options: item?.compatible ?? LibraryAudience.providers,
                    all: "All compatible", path: \.destinations)
            choices("Roles", options: LibraryAudience.roles, all: "All roles", path: \.recipients)
        }
    }

    private func choices(_ title: String, options: [String], all: String,
                         path: WritableKeyPath<LibraryAudience, Set<String>>) -> some View {
        let selected = audience[keyPath: path].intersection(options)
        let label = selected.count == options.count ? title : "\(title) · \(selected.count)"
        let id = "library-" + title.lowercased() + (item.map { "-" + $0.name } ?? "")
        let items = Self.options(options, all: all, id: id, selected: selected, providers: path == \.destinations) {
            key, checked in
            var value = audience
            if let key {
                if checked { value[keyPath: path].insert(key) } else { value[keyPath: path].remove(key) }
            } else {
                value[keyPath: path] = Set(options)
            }
            update(value)
        }
        return AstraMenu(label, style: .plain, items: items)
            .fixedSize()
            .accessibilityIdentifier(id)
            .help(LibraryAudience.names(options.filter(selected.contains)))
    }
}

extension LibraryModel {
    func disclosure(_ id: String, review: Bool = false) -> Binding<Bool> {
        Binding(get: { (review ? self.reviewExpanded : self.accessExpanded).contains(id) }, set: { expanded in
            if review {
                if expanded { self.reviewExpanded.insert(id) } else { self.reviewExpanded.remove(id) }
            } else {
                if expanded { self.accessExpanded.insert(id) } else { self.accessExpanded.remove(id) }
            }
        })
    }
}

struct LibraryRow: View {
    let workspace: Workspace
    let model: LibraryModel
    let item: LibraryItem
    let scope: String
    let rescan: @MainActor () -> Void
    var navigate: ((SetupSection) -> Void)?
    var expanded = false
    var protection = LibraryDraftProtection()
    @State private var showConfiguration = false
    private var connected: Bool { model.displaysLive(workspace.host) }
    private var selection: LibraryAudience? { model.selected[item.id] }
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(item.originLabel + " · " + scope).foregroundStyle(AstraStyle.muted)
                Spacer(minLength: 0)
                Text(item.status).font(.astra(.callout, weight: .medium)).accessibilityIdentifier("library-status-" + item.name)
            }
            if item.kind == "mcp" {
                Button("View configuration") { showConfiguration = true }
                    .accessibilityIdentifier("library-config-" + item.name)
                    .sheet(isPresented: $showConfiguration) {
                        MCPLibraryPreview(item: item, host: workspace.host)
                    }
            }
            notices.font(.astra(.callout)).disabled(protection.protected)
            if let selection, !item.compatible.isEmpty {
                let choice = selection.choice(for: item)
                let menus = LibraryMenus(audience: selection, item: item) { model.customize($0, item: item) }
                if choice.roles.isEmpty || choice.providers.isEmpty {
                    menus
                } else {
                    AstraDisclosure(choice.accessSummary, isExpanded: model.disclosure(item.id)) {
                        menus
                    }
                    .font(.astra(.callout))
                }
            }
            if expanded {
                Divider()
                Text(item.management).fontWeight(.medium)
                Text(item.sharing)
                if let effective = item.effective {
                    LibraryAccess(effective: effective, agents: workspace.host.snapshot?.agents ?? [], liveChats: item.liveChats)
                        .accessibilityIdentifier("library-access-" + item.name)
                }
                if item.imported || item.enabled || item.exclusionRequested {
                    grantedAccess
                }
                LibraryDetails(item: item, includeDestinations: item.providerPluginOnly || !item.blockedDestinations,
                               editingCredentials: protection.enteringSecrets)
                linkedFiles
                if let native = item.native, native.available && (!native.selectable || item.effective?["assigned"]?.isEmpty == false)
                    && !item.enabled && !item.exclusionRequested {
                    LibraryChatUse(workspace: workspace, item: item, catalog: model.catalog?.items ?? [], projectID: model.projectID)
                }
            }
            if item.native != nil && !item.imported && !item.enabled && item.alreadyAvailable && !item.compatible.isEmpty {
                Button("Edit access…") { model.beginReview(of: item) }
                    .disabled(!model.selected.isEmpty).accessibilityIdentifier("library-edit-" + item.name)
            }
            if item.imported || (item.native != nil && item.enabled) {
                if item.native == nil && item.savedEnabled && !item.changed && item.blocked == nil && !item.environment.isEmpty {
                    LibraryServiceSecrets(workspace: workspace, item: item, rescan: rescan, model: model,
                                          protection: protection)
                        .disabled(!connected)
                }
                if item.native == nil && item.serviceAuth != nil {
                    LibraryServiceAuthentication(workspace: workspace, item: item, model: model, protection: protection)
                        .disabled(!connected)
                }
                management.disabled(protection.protected)
            }
        }
        .font(.astra(size: 13))
        .padding(.horizontal, 12).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading).astraCard()
    }

    @ViewBuilder private var linkedFiles: some View {
        if let path = item.envFile {
            HStack(spacing: 6) {
                Text("Environment file")
                WorkspacePathButton(path: path, actionLabel: "Copy environment file path", showsReviewButton: true)
            }
        }
        if item.imported, !item.environment.isEmpty, let home = workspace.host.snapshot?.homeID {
            let files = LibraryBindings.shared.files(home: home, item: item)
            ForEach(files.keys.sorted(), id: \.self) { key in
                if let file = files[key] {
                    HStack(spacing: 6) {
                        Text("Linked file · \(key)")
                        WorkspacePathButton(path: file.path, actionLabel: "Copy linked file path", showsReviewButton: true)
                    }
                }
            }
        }
    }

    @ViewBuilder private var notices: some View {
        if let pending = model.held[item.id] {
            Text(verbatim: pending.reason).fontWeight(.medium)
        }
        if item.providerPluginOnly {
            if let match = model.nativeMatch(for: item), let native = match.native {
                Text("A matching name is available through \(LibraryAudience.label(native.provider)). Check the provider entry for access.")
                Button("View provider entry") { model.reveal(match) }
                    .accessibilityIdentifier("library-native-match-" + item.name)
            } else {
                Text("Check access in \(LibraryAudience.label(item.source)). No separate import is needed for native tools.")
            }
        }
        if let problem = item.blocked ?? item.authentication, item.native?.preview != true,
           !item.providerPluginOnly || expanded {
            ToolNotice(message: problem).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("library-problem-" + item.name)
        } else if item.changed {
            Text("Review the updated source before use.")
        }
        if let native = item.native, native.preview != true {
            if native.available && item.blocked == nil && !native.selectable && !native.hasExclusions &&
                !item.exclusionRequested && !item.changed && item.effective?["unknown"] == nil {
                Text("Available through \(LibraryAudience.label(native.provider)). No import needed.")
                    .accessibilityIdentifier("library-native-" + item.name)
            }
            Text(item.nativeAssignmentLabel(project: model.projectID))
                .accessibilityIdentifier("library-assignment-" + item.name)
            if let recovery = native.recovery, item.blocked == nil {
                Text(verbatim: recovery)
            }
            if let navigate, native.recovery != nil || item.blocked != nil {
                Button("Models & accounts…") { navigate(.models) }
            }
            if native.recovery != nil || item.blocked != nil {
                let full = native.provider == "codex" && item.isMarketplace
                Button(full ? "Refresh full directory" : "Retry verification") {
                    Task { await model.discover(host: workspace.host, force: true, provider: native.provider, full: full) }
                }
                .disabled(!connected || model.loadingProviders.contains(native.provider))
                .accessibilityIdentifier("library-recheck-" + item.name)
            }
        } else if item.native == nil && !item.providerPluginOnly && (item.blockedDestinations || item.configurationIssue) {
            LibraryDestinationIssues(item: item)
            if item.compatible.isEmpty || item.configurationIssue {
                if !expanded, let path = item.sourcePath { LibrarySourcePath(path: path) }
                if let match = model.nativeMatch(for: item), let native = match.native {
                    Button("View \(match.name) in \(LibraryAudience.label(native.provider))") {
                        model.reveal(match)
                    }
                    .accessibilityIdentifier("library-native-match-" + item.name)
                } else if let navigate, item.kind == "mcp" {
                    Button("Review workspace servers…") { navigate(.mcp) }
                }
                Button("Rescan after changes", action: rescan)
                    .help("Check the original files again")
                    .accessibilityIdentifier("library-recheck-" + item.name)
            } else {
                Text("Choose another destination in Edit access.")
            }
        } else if item.enabled && item.allowsAutostart && item.autostart == true {
            HStack {
                Text(verbatim: "Start with Multplx" + (item.startupStatus.map { " · " + $0 } ?? ""))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("library-startup-" + item.name)
                AstraIconButton("Refresh startup status for \(item.name)", icon: "refresh") { rescan() }
                    .accessibilityIdentifier("library-refresh-startup-" + item.name)
            }
        }
    }

    private var grantedAccess: some View {
        ViewThatFits(in: .horizontal) {
            HStack { accessLabels }.fixedSize()
            VStack(alignment: .leading, spacing: 3) { accessLabels }
        }.font(.astra(.callout))
    }

    @ViewBuilder private var accessLabels: some View {
        Text("For \(LibraryAudience.names(item.providers))")
        if let id = item.conversationID {
            let agent = workspace.host.snapshot?.agents.first { $0.id == id }
            Text("Only \(agent?.name ?? "the saved chat")")
        }
        AstraLabel(item.roles == LibraryAudience.roles ? "All roles" : LibraryAudience.names(item.roles), icon: "agent")
            .foregroundStyle(AstraStyle.muted)
    }

    private var management: some View {
        ViewThatFits(in: .horizontal) {
            HStack { use; Spacer(minLength: 0); controls }.fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 8) { use; controls }
        }
    }

    @ViewBuilder private var use: some View {
        if item.active {
            LibraryChatUse(workspace: workspace, item: item, catalog: model.catalog?.items ?? [], projectID: model.projectID)
        }
    }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            HStack { actions }.fixedSize()
            VStack(alignment: .leading) { actions }
        }.disabled(!model.selected.isEmpty)
    }

    @ViewBuilder private var actions: some View {
        Group {
            if item.enabled && !item.disabled && !item.compatible.isEmpty {
                Button("Edit access…") { model.beginReview(of: item) }
                    .help("Change access\(item.allowsAutostart ? " and startup" : "") for \(item.name)")
                    .accessibilityIdentifier("library-edit-" + item.name)
            }
            if item.native?.excludable != true && (item.savedEnabled || (item.native != nil && item.enabled)) {
                Button(item.native == nil ? "Disable" : "Unassign") { Task { await model.disable(item, host: workspace.host) } }
                    .accessibilityIdentifier("library-toggle-" + item.name)
                    .disabled(!connected)
                    .help(item.native != nil ? "Turn off this assignment. The provider still controls access." :
                          item.environment.isEmpty ? "Turn off \(item.name)" : "Turn off \(item.name) and clear its saved credentials")
            }
            if !item.enabled && !item.disabled && !item.compatible.isEmpty {
                Button(item.changed ? "Review changes" : item.native?.excludable == true ? "Review…" : item.native != nil ? "Assign…" : "Enable…") {
                    model.beginReview(of: item)
                }.accessibilityIdentifier((item.changed ? "library-review-changes-" : "library-toggle-") + item.name)
            }
            if let navigate, item.imported && item.source == "multplx" && item.kind == "mcp" {
                Button("Edit server…") {
                    workspace.host.toolDiscovery.mcpFocus = item.id
                    navigate(.mcp)
                }.accessibilityLabel("Edit \(item.name) in MCPs")
                    .accessibilityIdentifier("library-edit-server-" + item.name)
            }
            if item.imported {
                AstraIconButton("Remove \(item.name) from Multplx", icon: "trash") { model.removing = item }
                    .accessibilityIdentifier("library-remove-" + item.name).disabled(!connected)
            }
        }
    }
}

struct LibraryDetails: View {
    let item: LibraryItem
    var includeDestinations = true
    var editingCredentials = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !item.summary.isEmpty {
                if item.kind == "skill" {
                    ExtensionDetailText(text: item.summary, subject: "description")
                } else {
                    Text(verbatim: item.summary)
                }
            }
            if let path = item.sourcePath { LibrarySourcePath(path: path) }
            if let native = item.native {
                Text(verbatim: native.facts.joined(separator: " · "))
                Text(verbatim: native.control)
                if let exclusions = native.exclusions, !exclusions.isEmpty {
                    AstraDisclosure("Exclusions for this tool or a required integration") {
                        ForEach(exclusions.indices, id: \.self) { index in
                            Text(verbatim: exclusions[index].summary)
                        }
                        Text("An assignment cannot override an exclusion on a required integration.")
                    }
                }
                if let invocation = native.invocation {
                    Text(verbatim: invocation).font(.astra(.callout))
                }
            } else {
                // During entry the same command or endpoint is shown beside the trust notice.
                if !editingCredentials { ToolDetail(item: item) }
                if item.kind == "mcp" && item.active {
                    Text("Shared MCP connection · Full access permits validated calls. Provider and organization rules still apply.")
                }
            }
            if item.manual { Text("Add manually to a chat draft.") }
            if item.disabled && item.blocked == nil { Text("Enable at the source and rescan.") }
            ForEach(AstraStringItem.rows(item.warnings)) { row in
                let warning = row.text
                let directory = "Working directory — "
                if warning.hasPrefix(directory) {
                    let path = String(warning.dropFirst(directory.count))
                    HStack(spacing: 6) {
                        Text("Working directory · \(WorkspaceLocation.pathLabel(path))")
                        WorkspacePathButton(path: path, actionLabel: "Copy working directory path", showsReviewButton: true)
                    }
                } else {
                    HStack(spacing: 8) {
                        AstraIcon("circle-alert")
                        ToolNotice(message: warning)
                    }.fixedSize(horizontal: false, vertical: true)
                }
            }
            if includeDestinations { LibraryDestinationIssues(item: item) }
        }.textSelection(.enabled).font(.astra(.callout))
    }
}

private struct LibrarySourcePath: View {
    let path: String

    var body: some View {
        HStack(spacing: 6) {
            Text("Original · \(WorkspaceLocation.pathLabel(path))").lineLimit(1).truncationMode(.middle)
            WorkspacePathButton(path: path, actionLabel: "Copy original configuration path", showsReviewButton: true)
        }
    }
}

private struct LibraryDestinationIssues: View {
    let item: LibraryItem

    var body: some View {
        ForEach(item.incompatible.keys.sorted(), id: \.self) { provider in
            Text("\(LibraryAudience.label(provider)) · \(item.incompatible[provider] ?? "")")
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("library-conflict-\(item.name)-\(provider)")
        }
    }
}
