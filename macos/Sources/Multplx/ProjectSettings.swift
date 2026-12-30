import ScrollChrome
import SwiftUI

struct ProjectSettings: View {
    @Environment(NativeHostStore.self) private var host
    @Environment(\.settingsPageActive) private var active
    @Bindable var model: ProjectSettingsModel
    let home: URL?
    var pasteboard: NSPasteboard = .general
    @State private var showFilters = false
    @Environment(\.settingsReveal) private var reveal
    @FocusState private var searching: Bool

    var body: some View {
        let directory = model.directory
        SettingsPage(.projects) {
            VStack(alignment: .leading, spacing: 12) {
                toolbar(directory.projects.count)
                if !model.showingDetails { ProjectFeedback(model: model) }
                ScrollViewReader { proxy in
                    AstraScrollView {
                        LazyVStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
                            if directory.projects.isEmpty { empty }
                            ForEach(directory.sections) { section in
                                group(section, directory: directory)
                            }
                        }
                        .padding(.top, 18)
                        .padding(.bottom, 8)
                    }
                    // The first group may be offscreen in the lazy directory.
                    // Bring its actions into view without changing any filters.
                    .onChange(of: reveal, initial: true) { _, request in
                        if request?.target == "projects.rename" || request?.target == "projects.delete",
                           let first = directory.sections.first, first.group != nil {
                            proxy.scrollTo(first.id, anchor: .top)
                        }
                    }
                }
                .settingsTarget("projects.groups")
            }
        } actions: {
            AstraRefreshIndicator(refreshing: model.busy, label: "Updating projects")
            AstraIconButton("Refresh projects", icon: "refresh") { Task { await model.refresh() } }
                .disabled(model.busy || home == nil).settingsTarget("projects.refresh")
            Button { model.begin(.register) } label: { AstraLabel("Add project", icon: "plus") }
                .buttonStyle(AstraButtonStyle(primary: true))
                .disabled(model.busy || model.availableTarget == nil || model.showingDetails)
                .settingsTarget("projects.add")
        }
        .onChange(of: reveal, initial: true) { _, request in
            if request?.target == "projects.newGroup", !model.showingDetails { showFilters = true }
        }
        .task(id: home) {
            model.bind(home: home, host: host)
            await model.refresh()
        }
        // X, Escape and the backdrop all take the sheet's draft-aware close path.
        .sheet(isPresented: Binding(get: { model.showingDetails }, set: { _ in })) {
            ProjectSettingsSheet(model: model, pasteboard: pasteboard)
        }
    }

    private func toolbar(_ count: Int) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 9) {
                AstraIcon("search", size: 14).foregroundStyle(AstraStyle.muted)
                TextField("Search projects…", text: $model.search).textFieldStyle(.plain).astraKeyboardFocus()
                    .focused($searching)
                    .accessibilityIdentifier("projects-search")
                    .help("Find a project by alias, folder path or group")
                if !model.search.isEmpty {
                    AstraIconButton("Clear project search", icon: "circle-x", size: 13) {
                        model.search = ""
                        searching = true
                    }
                } else if active && !searching && !model.showingDetails {
                    Button("/") { searching = true }
                        .astraButtonStyle(.plain).keyboardShortcut("/", modifiers: [])
                        .font(.astra(.caption)).foregroundStyle(AstraStyle.muted)
                        .frame(width: 18, height: 18)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(AstraStyle.line))
                        .accessibilityLabel("Focus project search")
                }
            }
            .padding(.horizontal, 12).frame(maxWidth: 380, minHeight: 36).astraCard(radius: 7)
            .settingsTarget("projects.search")

            Button { showFilters.toggle() } label: {
                AstraLabel(model.filter == .all ? "Filters" : "Filters · 1", icon: "sliders-horizontal")
                    .frame(minHeight: 36)
            }
            .fixedSize()
            .accessibilityLabel("Filters")
            .astraPopover(isPresented: $showFilters) { filters }
            .settingsTarget("projects.filters")
            Spacer(minLength: 0)
            Text(verbatim: "\(count) " + (count == 1 ? "result" : "results"))
                .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
                .monospacedDigit().fixedSize()
        }
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 5) {
            option("All projects", .all)
            option("Selected project", .selected)
            option("Grouped", .grouped)
            option("Ungrouped", .ungrouped)
            if !model.groups.isEmpty {
                Divider()
                let choices = VStack(spacing: 5) {
                    ForEach(model.groups) { group in option(group.name, .group(group.id)) }
                }
                ViewThatFits(in: .vertical) {
                    choices
                    AstraScrollView { choices }
                }.frame(maxHeight: 180)
            }
            Divider()
            Button {
                showFilters = false
                model.begin(.create)
            } label: {
                AstraLabel("New group", icon: "folder-plus").frame(maxWidth: .infinity, alignment: .leading)
                    .padding(7).contentShape(Rectangle())
            }
            .astraButtonStyle(.plain).astraSelection(false)
            .disabled(model.availableTarget == nil || model.busy)
            .settingsTarget("projects.newGroup")
        }
        .font(SettingsLayout.rowFont).frame(width: 220).padding(10)
        .foregroundStyle(AstraStyle.text).background(AstraStyle.base)
        .onExitCommand { showFilters = false }
    }

    private func option(_ name: String, _ filter: ProjectDirectory.Filter) -> some View {
        let selected = model.filter == filter
        return Button {
            model.filter = filter
            showFilters = false
        } label: {
            HStack {
                Text(verbatim: name).lineLimit(1)
                Spacer()
                if selected { AstraIcon("check") }
            }
            .padding(7).contentShape(Rectangle())
        }
        .astraButtonStyle(.plain).astraSelection(selected)
        .accessibilityAddTraits(selected ? .isSelected : []).help(name)
    }

    @ViewBuilder private var empty: some View {
        if model.filtering {
            Text("No matching projects.").foregroundStyle(AstraStyle.muted)
            Button("Clear filters") { model.search = ""; model.filter = .all }
        } else if model.catalog != nil {
            Text("Add a local Git repository to get started.").foregroundStyle(AstraStyle.muted)
        }
    }

    private func group(_ section: ProjectDirectory.Section, directory: ProjectDirectory) -> some View {
        let collapsed = model.isCollapsed(section.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Button { model.toggle(section.id) } label: {
                    HStack(spacing: 9) {
                        AstraIcon(collapsed ? "chevron-right" : "chevron-down", size: 14)
                        Text(verbatim: section.name).fontWeight(.medium).lineLimit(1)
                        Text("\(section.projects.count)").monospacedDigit()
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 28).contentShape(Rectangle())
                }
                .astraButtonStyle(.plain).astraSelection(false)
                .accessibilityIdentifier(section.group == nil ? "projects-ungrouped" : "projects-group-\(section.name)")
                .accessibilityLabel(Text(verbatim: section.name))
                .accessibilityValue("\(section.projects.count) projects, \(collapsed ? "Collapsed" : "Expanded")")
                .help(section.name)
                if let group = section.group {
                    Group {
                        AstraIconButton("Rename", icon: "rename", size: 14, help: "Rename \(group.name)") {
                            model.begin(.rename(group))
                        }.settingsTarget("projects.rename", when: section.id == directory.sections.first?.id)
                        AstraIconButton("Delete", icon: "trash", size: 14, help: "Delete \(group.name)") {
                            model.begin(.delete(group))
                        }.settingsTarget("projects.delete", when: section.id == directory.sections.first?.id)
                    }.disabled(model.availableTarget == nil || model.busy)
                }
            }
            .foregroundStyle(AstraStyle.muted).font(SettingsLayout.secondaryFont)
            if !collapsed {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if section.projects.isEmpty {
                        Text("Open a project to add it to this group.")
                            .foregroundStyle(AstraStyle.muted).padding(16)
                    }
                    ForEach(section.projects) { project in
                        if project.id != section.projects.first?.id { Divider() }
                        row(project, path: directory.disambiguation(project))
                    }
                }
                .astraCard(radius: 11)
            }
        }
    }

    private func row(_ project: NativeProject, path: String?) -> some View {
        let current = model.catalog?.main?.projectID == project.id
        let name = path == nil ? project.displayName : WorkspaceLocation.distinguish(project.displayName, id: project.id)
        return Button { model.inspect(project) } label: {
            HStack(spacing: 12) {
                AstraIcon("folder").frame(width: 30, height: 30)
                    .background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 8))
                Text(verbatim: project.displayName).lineLimit(1).truncationMode(.middle)
                if current { AstraIcon("check", size: 14).help("Default for new work") }
                Spacer(minLength: 0)
                if let path {
                    Text(verbatim: path).lineLimit(1).truncationMode(.middle)
                        .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
                }
                AstraIcon("chevron-right", size: 12).foregroundStyle(AstraStyle.muted)
            }
            .padding(.horizontal, 16).frame(minHeight: SettingsLayout.rowHeight)
            .contentShape(Rectangle())
        }
        .astraButtonStyle(.plain).astraSelection(false)
        .accessibilityLabel(Text(verbatim: "Manage \(name)"))
        .accessibilityValue(Text(verbatim: [current ? "Default for new work" : nil, path].compactMap { $0 }.joined(separator: ", ")))
        .help(name)
    }
}

struct ProjectFeedback: View {
    let model: ProjectSettingsModel

    var body: some View {
        if let error = model.error ?? model.connectionIssue {
            AstraLabel(error, icon: "circle-alert").lineLimit(4).textSelection(.enabled)
                .accessibilityIdentifier("projects-error").help(error)
        } else if let notice = model.notice {
            AstraLabel(notice, icon: "circle-info").textSelection(.enabled)
        }
    }
}
