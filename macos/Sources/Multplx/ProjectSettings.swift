import SwiftUI

struct ProjectSettings: View {
    @Bindable var model: ProjectSettingsModel
    let home: URL?
    var pasteboard: NSPasteboard = .general

    var body: some View {
        GeometryReader { bounds in
            content(compact: bounds.size.height < 430)
        }
        .disabled(model.busy)
        .task { await model.run(home: home) }
    }

    private func content(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 14) {
            HStack {
                Text("Projects").font(.system(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Button { Task { await model.run(home: home) } } label: { AstraIcon("rotate-cw") }
                    .accessibilityLabel("Refresh projects").help("Refresh projects")
                Button("New group") { model.begin(.create) }
                    .disabled(model.catalog == nil)
                Button { model.begin(.register) } label: { AstraLabel("Add project", icon: "plus") }
                    .buttonStyle(AstraButtonStyle(primary: true)).disabled(model.catalog == nil)
            }
            .disabled(model.edit != nil)
            if let error = model.error {
                AstraLabel(error, icon: "circle-alert").lineLimit(4).textSelection(.enabled)
                    .accessibilityIdentifier("projects-error")
                    .help(error).padding(10).astraCard()
            }
            if let edit = model.edit {
                editor(edit)
            } else if model.catalog != nil {
                if compact && !model.groups.isEmpty {
                    HStack {
                        Picker("Service groups", selection: $model.selection) {
                            Text("All projects").tag(String?.none)
                            ForEach(model.groups) { group in
                                Text(verbatim: "\(group.name)  ·  \(group.checkoutIds.count)").tag(Optional(group.name))
                            }
                        }.labelsHidden().lineLimit(1)
                        if let group = model.selected { groupActions(group.name) }
                    }.padding(8).astraCard()
                } else {
                    groups
                }
            }
            if let catalog = model.catalog, !compact || model.edit == nil {
                HStack {
                    AstraIcon("search")
                    TextField("Find by project, alias or path", text: $model.search).textFieldStyle(.plain)
                        .accessibilityIdentifier("projects-search")
                    Text("\(catalog.projects.count) registered").foregroundStyle(AstraStyle.muted)
                }.padding(10).astraCard(radius: 9)
                ScrollView {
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

    @ViewBuilder private func groupActions(_ name: String) -> some View {
        Button("Rename") { model.begin(.rename(name)) }
        Button("Delete") { model.begin(.delete(name)) }
    }

    private var groups: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Service groups").font(.system(size: 14, weight: .semibold))
            if model.groups.isEmpty {
                Text("Group related repositories, such as an app, its configuration and deployment scripts.")
                    .foregroundStyle(AstraStyle.muted)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        AstraSegment(title: "All projects", selected: model.selection == nil) { model.selection = nil }
                        ForEach(model.groups) { group in
                            AstraSegment(title: "\(group.name)  ·  \(group.checkoutIds.count)", selected: group.name == model.selection) {
                                model.selection = group.name
                            }
                            .accessibilityIdentifier("projects-group-\(group.name)")
                        }
                    }
                }.scrollBounceBehavior(.basedOnSize)
                if let group = model.selected {
                    HStack {
                        Text("Manage membership in \(group.name)").lineLimit(2).help(group.name)
                        Spacer()
                        groupActions(group.name)
                    }
                }
            }
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading).astraCard()
    }

    private func row(_ project: RegisteredProjects.Project) -> some View {
        ForEach(project.checkouts) { checkout in
            let name = model.checkoutName(project, checkout)
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        AstraLabel(name, icon: "folder").fontWeight(.semibold).lineLimit(1).help(name)
                        WorkspacePathButton(path: checkout.canonicalPath, actionLabel: "Copy \(name) path", pasteboard: pasteboard)
                        let aliases = WorkspaceLocation.aliases(project.aliases)
                        if !aliases.isEmpty {
                            Text(verbatim: aliases).foregroundStyle(AstraStyle.muted).lineLimit(1)
                        }
                    }
                    let labels = model.groups.filter { $0.checkoutIds.contains(checkout.id) }.map(\.name)
                    if !labels.isEmpty {
                        AstraLabel(labels.joined(separator: "  ·  "), icon: "folders").font(.system(size: 12))
                            .padding(.leading, 24).foregroundStyle(AstraStyle.muted)
                    }
                }
                Spacer()
                if let group = model.selected {
                    if group.checkoutIds.contains(checkout.id) {
                        Button("Remove from group…") { model.begin(.remove(group.name, checkout.id, name)) }
                            .accessibilityLabel("Remove \(name) from \(group.name)")
                    } else {
                        Button("Add") {
                            Task { await model.run(home: home, arguments: ["group", "add", group.name, checkout.id]) }
                        }
                        .disabled(project.checkouts.contains { group.checkoutIds.contains($0.id) })
                        .accessibilityLabel("Add \(name) to \(group.name)")
                    }
                }
            }.padding(.vertical, 14).padding(.trailing, 6)
        }
    }

    private func editor(_ edit: ProjectSettingsModel.Edit) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            switch edit {
            case .remove(let name, _, let project):
                Text("Remove \(project) from \(name)?")
                Text("The project stays registered. Files and tasks stay in place.").foregroundStyle(AstraStyle.muted)
            case .delete(let name):
                Text("Delete the group “\(name)”?")
                Text("Only the group and its memberships will be deleted. Projects, files and tasks stay in place.")
                    .foregroundStyle(AstraStyle.muted)
            default:
                HStack {
                    TextField(edit == .register ? "Absolute path to a Git repository" : "Group name", text: $model.input)
                        .accessibilityIdentifier("projects-input")
                        .astraField().onSubmit { Task { await model.submit(home: home) } }
                    if edit == .register {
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
                    Text("Registration remembers this checkout without changing files or granting provider access.")
                        .foregroundStyle(AstraStyle.muted)
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { model.begin(nil) }
                Button(edit.title) { Task { await model.submit(home: home) } }
                    .buttonStyle(AstraButtonStyle(primary: true))
            }
        }.padding(14).astraCard()
    }
}
