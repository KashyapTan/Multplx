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
            if let problem = item.blocked ?? item.authentication {
                Text(verbatim: problem).font(.callout).textSelection(.enabled).padding(.leading, 24)
            } else if item.changed {
                Text("Review the updated source before use.").font(.callout).padding(.leading, 24)
            }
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
                LibraryDetails(item: item)
            }
            if item.imported {
                if item.savedEnabled && !item.changed && item.blocked == nil && !item.environment.isEmpty {
                    LibraryServiceSecrets(workspace: workspace, item: item, rescan: rescan)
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

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Toggle(item.name, isOn: selected).toggleStyle(.checkbox).labelsHidden()
                    .disabled(item.compatible.isEmpty).accessibilityIdentifier("library-select-" + item.name)
                Button { expanded.toggle() } label: {
                    HStack(spacing: 6) {
                        AstraIcon(item.kind == "mcp" ? "server" : "skill").foregroundStyle(AstraStyle.muted)
                        Text(verbatim: item.name).fontWeight(.medium)
                            .lineLimit(expanded ? nil : 1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        AstraIcon(expanded ? "chevron-down" : "chevron-right", size: 13)
                            .flipsForRightToLeftLayoutDirection(true)
                    }.frame(minHeight: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("\(expanded ? "Hide" : "Show") details for \(item.name)")
                .accessibilityIdentifier("library-details-" + item.name)
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                .accessibilityHint(expanded ? "Hide details" : "Show details")
                Text(item.status).font(.callout.weight(.medium)).fixedSize()
                    .foregroundStyle(item.active ? AstraStyle.text : AstraStyle.muted)
                    .accessibilityIdentifier("library-status-" + item.name)
            }
            Text("\(item.kind == "mcp" ? "MCP" : "Skill") · \(LibraryAudience.label(item.source)) · \(scope)")
                .font(.callout).foregroundStyle(AstraStyle.muted).padding(.leading, 24)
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
        if item.kind == "skill" && item.active {
            LibrarySkillUse(workspace: workspace, item: item)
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
            if item.savedEnabled {
                Button("Disable") { Task { await model.disable(item, host: workspace.host) } }
                    .accessibilityIdentifier("library-toggle-" + item.name)
            }
            if !item.enabled && !item.disabled && !item.compatible.isEmpty {
                Button(item.changed ? "Review changes" : "Enable…") {
                    model.select(item, true)
                    model.beginReview()
                }.accessibilityIdentifier((item.changed ? "library-review-changes-" : "library-toggle-") + item.name)
            }
            AstraIconButton("Remove \(item.name) from Multplx", icon: "trash") { model.removing = item }
                .accessibilityIdentifier("library-remove-" + item.name)
        }
    }
}

struct LibraryDetails: View {
    let item: LibraryItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !item.summary.isEmpty { Text(verbatim: item.summary) }
            if !item.detail.isEmpty {
                Text(verbatim: item.detail).font(.system(size: 12, design: .monospaced))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if item.manual { Text("Add manually to a chat draft.") }
            if item.disabled && item.blocked == nil { Text("Enable at the source and rescan.") }
            ForEach(item.warnings.indices, id: \.self) { index in
                AstraLabel(item.warnings[index], icon: "circle-alert")
            }
            ForEach(item.incompatible.keys.sorted(), id: \.self) { provider in
                Text("\(LibraryAudience.label(provider)) · \(item.incompatible[provider] ?? "")")
            }
        }.textSelection(.enabled).font(.callout)
    }
}
