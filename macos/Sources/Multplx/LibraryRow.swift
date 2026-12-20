import SwiftUI

struct LibraryMenus: View {
    let audience: LibraryAudience
    var item: LibraryItem?
    let update: (LibraryAudience) -> Void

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
        return Menu(label) {
            Button(all) {
                var value = audience
                value[keyPath: path] = Set(options)
                update(value)
            }
            Divider()
            ForEach(options, id: \.self) { key in
                Toggle(LibraryAudience.label(key), isOn: Binding(get: { selected.contains(key) }, set: { on in
                    var value = audience
                    if on { value[keyPath: path].insert(key) } else { value[keyPath: path].remove(key) }
                    update(value)
                }))
            }
        }
        .menuStyle(.borderlessButton).fixedSize()
        .accessibilityIdentifier("library-" + title.lowercased() + (item.map { "-" + $0.name } ?? ""))
        .help(LibraryAudience.names(options.filter(selected.contains)))
    }
}

struct LibraryRow: View {
    let workspace: Workspace
    let model: LibraryModel
    let item: LibraryItem
    let scope: String
    let rescan: @MainActor () -> Void
    @State private var expanded = false
    private var selection: LibraryAudience? { model.selected[item.id] }
    private var selected: Binding<Bool> {
        Binding(get: { selection != nil }, set: { model.select(item, $0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            header
            notices.font(.callout).padding(.leading, 24)
            if let selection {
                let choice = selection.choice(for: item)
                let menus = LibraryMenus(audience: selection, item: item) { model.customize($0, item: item) }
                if choice.roles.isEmpty || choice.providers.isEmpty {
                    menus
                } else {
                    AstraDisclosure(choice.accessSummary) {
                        menus
                    }
                    .font(.callout)
                }
            }
            if expanded {
                Divider()
                if !item.compatible.isEmpty {
                    Text("Compatible with \(LibraryAudience.names(item.compatible))")
                }
                if item.imported && !item.active {
                    grantedAccess
                }
                LibraryDetails(item: item, includeDestinations: !item.blockedDestinations)
                linkedFiles
            }
            if item.imported {
                if item.savedEnabled && !item.changed && item.blocked == nil && !item.environment.isEmpty {
                    LibraryServiceSecrets(workspace: workspace, item: item, rescan: rescan, model: model)
                }
                if item.serviceAuth != nil {
                    LibraryServiceAuthentication(workspace: workspace, item: item, model: model)
                }
                management
            }
        }
        .font(.system(size: 13))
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
        if let problem = item.blocked ?? item.authentication {
            ToolNotice(message: problem).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("library-problem-" + item.name)
        } else if item.changed {
            Text("Review the updated source before use.")
        }
        if item.blockedDestinations {
            LibraryDestinationIssues(item: item)
            if item.compatible.isEmpty {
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

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Toggle(item.name, isOn: selected).toggleStyle(.checkbox).labelsHidden()
                    .disabled(item.compatible.isEmpty).accessibilityIdentifier("library-select-" + item.name)
                    .accessibilityLabel("Select \(item.name) from \(LibraryAudience.label(item.source))")
                    .help("Select \(item.name) for review with other tools")
                ExtensionDisclosure(name: item.name, status: nil, attention: false, expanded: expanded) {
                    expanded.toggle()
                }
                .accessibilityIdentifier("library-details-" + item.name)
                Text(item.status).font(.callout.weight(.medium)).fixedSize()
                    .foregroundStyle(item.active ? AstraStyle.text : AstraStyle.muted)
                    .accessibilityIdentifier("library-status-" + item.name)
            }
            HStack {
                let origin = "\(item.kind == "mcp" ? "MCP" : "Skill") · \(LibraryAudience.label(item.source))"
                HStack(spacing: 8) {
                    AstraIcon(item.kind == "mcp" ? "server" : "skill")
                    ViewThatFits(in: .horizontal) {
                        Text("\(origin) · \(scope)").fixedSize()
                        Text("\(origin)\n\(scope)").fixedSize(horizontal: false, vertical: true)
                    }
                }.font(.callout).foregroundStyle(AstraStyle.muted)
                Spacer(minLength: 0)
                if !item.imported && !item.compatible.isEmpty && model.selected.isEmpty {
                    Button("Add…") { model.beginReview(of: item) }
                        .fixedSize().help("Review \(item.name) and choose who can use it")
                        .accessibilityLabel("Review and add \(item.name)")
                        .accessibilityIdentifier("library-add-" + item.name)
                }
            }.padding(.leading, 24)
            if item.active { grantedAccess.padding(.leading, 24) }
        }
    }

    private var grantedAccess: some View {
        ViewThatFits(in: .horizontal) {
            HStack { accessLabels }.fixedSize()
            VStack(alignment: .leading, spacing: 3) { accessLabels }
        }.font(.callout)
    }

    @ViewBuilder private var accessLabels: some View {
        Text("For \(LibraryAudience.names(item.providers))")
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
            LibraryChatUse(workspace: workspace, item: item)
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
            if item.savedEnabled {
                Button("Disable") { Task { await model.disable(item, host: workspace.host) } }
                    .accessibilityIdentifier("library-toggle-" + item.name)
                    .help(item.environment.isEmpty ? "Turn off \(item.name)" : "Turn off \(item.name) and clear its saved credentials")
            }
            if !item.enabled && !item.disabled && !item.compatible.isEmpty {
                Button(item.changed ? "Review changes" : "Enable…") {
                    model.beginReview(of: item)
                }.accessibilityIdentifier((item.changed ? "library-review-changes-" : "library-toggle-") + item.name)
            }
            AstraIconButton("Remove \(item.name) from Multplx", icon: "trash") { model.removing = item }
                .accessibilityIdentifier("library-remove-" + item.name)
        }
    }
}

struct LibraryDetails: View {
    let item: LibraryItem
    var includeDestinations = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !item.summary.isEmpty {
                if item.kind == "skill" {
                    ExtensionDetailText(text: item.summary, subject: "description")
                } else {
                    Text(verbatim: item.summary)
                }
            }
            ToolDetail(item: item)
            if item.manual { Text("Add manually to a chat draft.") }
            if item.disabled && item.blocked == nil { Text("Enable at the source and rescan.") }
            ForEach(item.warnings.indices, id: \.self) { index in
                let warning = item.warnings[index]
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
        }.textSelection(.enabled).font(.callout)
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
