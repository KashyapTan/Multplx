import SwiftUI

struct ProjectSettings: View {
    @Environment(NativeHostStore.self) private var host
    @Bindable var model: ProjectSettingsModel
    let home: URL?
    var pasteboard: NSPasteboard = .general

    var body: some View {
        GeometryReader { bounds in
            content(compact: bounds.size.height < 430)
        }
        .task(id: home) {
            model.bind(home: home, host: host)
            await model.refresh()
        }
    }

    private func content(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 14) {
            HStack {
                Text("Projects").font(.system(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                AstraIconButton("Refresh projects", icon: "refresh") { Task { await model.refresh() } }.disabled(model.busy)
                Button { model.begin(.register) } label: { AstraLabel("Add project", icon: "plus") }
                    .buttonStyle(AstraButtonStyle(primary: true)).disabled(model.busy || model.target == nil || model.edit != nil)
            }
            if let error = model.error ?? model.connectionIssue {
                AstraLabel(error, icon: "circle-alert").lineLimit(4).textSelection(.enabled)
                    .accessibilityIdentifier("projects-error")
                    .help(error).padding(10).astraCard()
            }
            if let notice = model.notice {
                AstraLabel(notice, icon: "circle-info").textSelection(.enabled).padding(10).astraCard()
            }
            if let edit = model.edit {
                editor(edit).disabled(model.busy)
            } else if model.catalog != nil {
                groups(compact: compact).disabled(model.busy)
            }
            if let catalog = model.catalog, !compact || model.edit == nil {
                HStack {
                    AstraIcon("search")
                    TextField("Find by project, alias or path", text: $model.search).textFieldStyle(.plain)
                        .accessibilityIdentifier("projects-search")
                    Text("\(catalog.projects.count) registered").foregroundStyle(AstraStyle.muted)
                }.padding(10).astraCard(radius: 9)
                AstraScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        let projects = model.visibleProjects
                        if projects.isEmpty {
                            Text(catalog.projects.isEmpty ? "Add a local Git repository to get started." : "No matching projects.")
                                .foregroundStyle(AstraStyle.muted).padding(.vertical, 22)
                        }
                        ForEach(projects) { project in
                            row(project)
                            Divider()
                        }
                    }
                }
                .disabled(model.edit != nil)
            } else { Spacer() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func groupActions(_ group: NativeProjectGroup) -> some View {
        AstraIconButton("Rename", icon: "rename") { model.begin(.rename(group)) }
            .help("Rename \(group.name)").disabled(model.target == nil)
        AstraIconButton("Delete", icon: "trash") { model.begin(.delete(group)) }
            .help("Delete \(group.name)").disabled(model.target == nil)
    }

    private func groups(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button { model.groupsExpanded.toggle() } label: {
                    HStack(spacing: 8) {
                        AstraIcon(model.groupsExpanded ? "chevron-down" : "chevron-right", size: 14)
                        Text("Service groups").font(.system(size: 14, weight: .medium))
                        Text("\(model.groups.count)").foregroundStyle(AstraStyle.muted)
                        Spacer()
                    }.contentShape(Rectangle()).frame(minHeight: 24)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("projects-groups")
                .accessibilityValue(model.groupsExpanded ? "Expanded" : "Collapsed")
                if model.groupsExpanded {
                    AstraIconButton("New group", icon: "folder-plus") { model.begin(.create) }.disabled(model.target == nil)
                }
            }
            if model.groupsExpanded {
                if model.groups.isEmpty {
                    Text("Create a group to organize related repositories.")
                        .foregroundStyle(AstraStyle.muted)
                } else if compact {
                    HStack {
                        Picker("Service groups", selection: $model.selection) {
                            Text("All projects").tag(String?.none)
                            ForEach(model.groups) { group in
                                Text(verbatim: "\(group.name)  ·  \(group.projectIDs.count)").tag(Optional(group.id))
                            }
                        }.labelsHidden().lineLimit(1)
                        if let group = model.selected { groupActions(group) }
                    }
                } else {
                    groupList
                }
            }
        }.padding(compact ? 8 : 10).frame(maxWidth: .infinity, alignment: .leading).astraCard()
    }

    @ViewBuilder private var groupList: some View {
        AstraScrollView(.horizontal) {
            HStack(spacing: 4) {
                AstraSegment(title: "All projects", selected: model.selection == nil) { model.selection = nil }
                ForEach(model.groups) { group in
                    AstraSegment(title: "\(group.name)  ·  \(group.projectIDs.count)", selected: group.id == model.selection) {
                        model.selection = group.id
                    }
                    .accessibilityIdentifier("projects-group-\(group.name)")
                }
            }
        }.scrollBounceBehavior(.basedOnSize)
        if let group = model.selected {
            HStack {
                AstraLabel(group.name, icon: "folders").lineLimit(2).help(group.name)
                Spacer()
                groupActions(group)
            }
        }
    }

    private func row(_ project: NativeProject) -> some View {
        let name = model.checkoutName(project)
        let target = model.busy ? nil : model.target
        let current = model.catalog?.main?.projectID == project.id
        return HStack {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    AstraLabel(name, icon: "folder").fontWeight(.semibold).lineLimit(1).help(name)
                    WorkspacePathButton(path: project.path, actionLabel: "Copy \(name) path", pasteboard: pasteboard)
                }
                let labels = model.groups.filter { $0.projectIDs.contains(project.id) }.map(\.name)
                if !labels.isEmpty {
                    AstraLabel(labels.joined(separator: "  ·  "), icon: "folders").font(.system(size: 12))
                        .padding(.leading, 24).foregroundStyle(AstraStyle.muted).lineLimit(2)
                }
            }
            Spacer()
            if let group = model.selected {
                if group.projectIDs.contains(project.id) {
                    AstraIconButton("Remove \(name) from \(group.name)", icon: "minus") {
                        model.begin(.remove(group, project))
                    }.disabled(target == nil)
                } else {
                    AstraIconButton("Add \(name) to \(group.name)", icon: "plus") {
                        if let target { Task { await model.membership(group, project, member: true, target: target) } }
                    }
                    .disabled(target == nil)
                }
            } else if current {
                AstraLabel("Selected", icon: "check").foregroundStyle(AstraStyle.muted)
            } else {
                Button("Use") {
                    if let target { Task { await model.use(project, target: target) } }
                }
                .disabled(target == nil)
                .accessibilityLabel("Use \(name)").help("Use for new work. Existing tasks keep their checkouts.")
            }
            Menu {
                Button("Set commit author…") { model.begin(.author(project)) }
                Button("Clear commit author…") { model.begin(.clearAuthor(project)) }
                Divider()
                Button("Set alias…") { model.begin(.alias(project)) }
                Button("Review access") {
                    if let target { Task { await model.use(project, target: target, review: true) } }
                }
                Button("Locate moved folder…") { model.begin(.locate(project)) }
            } label: {
                Image(systemName: "ellipsis").accessibilityLabel("Manage \(name)")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .frame(width: 28, height: 28).contentShape(Rectangle())
            .accessibilityLabel("Manage \(name)").help("Manage \(name)").disabled(target == nil)
        }.padding(.vertical, 14).padding(.trailing, 6)
    }

    private func editor(_ edit: ProjectSettingsModel.Edit) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            switch edit {
            case .author(let project):
                Text("Commit author for \(model.checkoutName(project))")
                HStack {
                    TextField("Author name", text: $model.input).accessibilityIdentifier("projects-author-name").astraField()
                    TextField("Author email", text: $model.email).accessibilityIdentifier("projects-author-email").astraField()
                }
                Text("Only future implementation tasks use this author. Git settings stay unchanged.")
                    .foregroundStyle(AstraStyle.muted)
            case .clearAuthor(let project):
                Text("Clear the commit author override for \(model.checkoutName(project))?")
                Text("Future implementation tasks will use the default Git identity.").foregroundStyle(AstraStyle.muted)
            case .remove(let group, let project):
                Text("Remove \(model.checkoutName(project)) from \(group.name)?")
                Text("The project stays registered. Files and tasks stay in place.").foregroundStyle(AstraStyle.muted)
            case .delete(let group):
                Text("Delete the group “\(group.name)”?")
                Text("This deletes the group and its memberships. Projects, files and tasks stay in place.")
                    .foregroundStyle(AstraStyle.muted)
            default:
                if case .locate(let project) = edit {
                    Text("Locate the original checkout for \(model.checkoutName(project)).")
                }
                let alias = if case .alias = edit { true } else { false }
                HStack {
                    TextField(edit.pathEntry ? "Absolute path to a Git repository" : alias ? "Project alias" : "Group name",
                              text: $model.input)
                        .accessibilityIdentifier("projects-input")
                        .astraField().onSubmit { Task { await model.submit() } }
                    if edit.pathEntry {
                        Button("Browse…") {
                            let panel = NSOpenPanel()
                            panel.canChooseFiles = false
                            panel.canChooseDirectories = true
                            panel.canCreateDirectories = false
                            if panel.runModal() == .OK, let path = panel.url?.path { model.input = path }
                        }
                    }
                }
                if edit == .register {
                    Text("Choose a local Git repository with a commit. Files and provider access stay unchanged.")
                        .foregroundStyle(AstraStyle.muted)
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { model.begin(nil) }
                if model.needsReview {
                    Button("Review changes") { model.reviewChanges() }.disabled(model.target == nil)
                } else {
                    Button(edit.title) { Task { await model.submit() } }
                        .buttonStyle(AstraButtonStyle(primary: true))
                }
            }
        }.padding(14).astraCard()
    }
}
