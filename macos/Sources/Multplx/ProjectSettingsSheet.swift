import SwiftUI

/// One sheet keeps the reviewed checkout in place while the editor is open.
/// Cancelling an edit returns to that checkout, never to a different project.
struct ProjectSettingsSheet: View {
    @Bindable var model: ProjectSettingsModel
    let pasteboard: NSPasteboard
    @State private var confirmDiscard = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(verbatim: title).font(.astra(.title3, weight: .semibold))
                    .lineLimit(2).truncationMode(.middle).accessibilityAddTraits(.isHeader)
                Spacer()
                AstraRefreshIndicator(refreshing: model.busy, label: "Updating projects")
                if model.connectionIssue != nil {
                    AstraIconButton("Refresh projects", icon: "refresh") { Task { await model.refresh() } }
                        .disabled(model.busy)
                }
                AstraIconButton("Close project details", icon: "x", action: close)
                    .keyboardShortcut(.cancelAction).disabled(model.busy)
            }
            ProjectFeedback(model: model)
            if let edit = model.edit {
                editor(edit).disabled(model.busy)
            } else if let project = model.inspected {
                details(project)
            } else if model.inspectedID != nil {
                Text("This project changed. Close details and review the latest list.")
            }
        }
        .font(SettingsLayout.rowFont)
        .padding(22).frame(width: 480, alignment: .leading)
        .astraPanel().buttonStyle(AstraButtonStyle())
        .interactiveDismissDisabled()
        .astraModalClose(disabled: model.busy, close: close)
        .astraAlert("Discard changes?", isPresented: $confirmDiscard) {
            Button("Keep editing", role: .cancel) {}
            Button("Discard changes", role: .destructive) { model.closeLayer() }
        }
    }

    private var title: String {
        switch model.edit {
        case .register: "Add project"
        case .create: "New group"
        case .rename: "Rename group"
        case .delete: "Delete group?"
        case .remove: "Remove project?"
        case .locate: "Locate moved folder"
        case .alias(let project): "Set alias for \(model.checkoutName(project))"
        case .author: "Set commit author"
        case .clearAuthor: "Clear commit author?"
        case nil: model.inspected.map(model.checkoutName) ?? "Project details"
        }
    }

    private func close() {
        guard !model.busy else { return }
        if model.hasDraft { confirmDiscard = true }
        else { model.closeLayer() }
    }

    private func details(_ project: NativeProject) -> some View {
        let name = model.checkoutName(project)
        let target = model.availableTarget
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(verbatim: project.path)
                    .textSelection(.enabled).lineLimit(3).truncationMode(.middle)
                    .foregroundStyle(AstraStyle.muted).help(project.path)
                Spacer()
                WorkspacePathButton(path: project.path, actionLabel: "Copy \(name) path", pasteboard: pasteboard)
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    if model.catalog?.main?.projectID == project.id {
                        AstraLabel("Default for new work", icon: "check")
                    } else {
                        Button("Use for new work") {
                            if let target { Task { await model.use(project, target: target) } }
                        }
                        .buttonStyle(AstraButtonStyle(primary: true))
                        .help("Existing tasks keep their checkouts.")
                    }
                    Spacer()
                    Button("Review access") {
                        if let target { Task { await model.use(project, target: target, review: true) } }
                    }
                }
                HStack {
                    Button("Set alias…") { model.begin(.alias(project)) }
                    Button("Locate moved folder…") { model.begin(.locate(project)) }
                }
                HStack {
                    Button("Set commit author…") { model.begin(.author(project)) }
                    Button("Clear commit author…") { model.begin(.clearAuthor(project)) }
                }
                Divider()
                HStack {
                    Text("Groups").font(SettingsLayout.sectionFont)
                    Spacer()
                    AstraIconButton("New group", icon: "folder-plus") { model.begin(.create) }
                }
                if model.groups.isEmpty {
                    Text("Create a group to organize related repositories.").foregroundStyle(AstraStyle.muted)
                } else {
                    AstraScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(model.groups) { group in
                                HStack {
                                    Text(verbatim: group.name).lineLimit(1).help(group.name)
                                    Spacer()
                                    if group.projectIDs.contains(project.id) {
                                        Text("Member").font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
                                        AstraIconButton("Remove \(name) from \(group.name)", icon: "minus") {
                                            model.begin(.remove(group, project))
                                        }
                                    } else {
                                        AstraIconButton("Add \(name) to \(group.name)", icon: "plus") {
                                            if let target {
                                                Task { await model.membership(group, project, member: true, target: target) }
                                            }
                                        }
                                    }
                                }.frame(height: 32)
                            }
                        }.padding(.trailing, 6)
                    }.frame(height: min(136, CGFloat(model.groups.count) * 34))
                }
            }
            .disabled(model.busy || target == nil)
        }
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
                        .astraField()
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
                Button("Cancel", action: close)
                if model.needsReview {
                    Button("Review changes") { model.reviewChanges() }.disabled(model.availableTarget == nil)
                } else {
                    Button(edit.title, role: edit.destructive ? .destructive : nil) { Task { await model.submit() } }
                        .buttonStyle(AstraButtonStyle(primary: !edit.destructive))
                        .keyboardShortcut(edit.destructive ? nil : .defaultAction)
                }
            }
        }
    }
}
