import SwiftUI

struct LibraryFilterMenu<Scope: View>: View {
    @Bindable var model: LibraryModel
    let spaceBelow: CGFloat
    @ViewBuilder let scope: () -> Scope

    var body: some View {
        let filters = model.filters
        let providers = Set(LibraryAudience.providers + model.index.sources + [model.source, filters.provider])
        let types = Set(model.index.types + ["Skill", "MCP", filters.type])
        ToolFilterButton(count: filters.count + (model.source.isEmpty ? 0 : 1), spaceBelow: spaceBelow) {
            model.filters = LibraryFilters()
            model.source = ""
        } content: {
            ToolFilterGroup("Type") {
                ForEach(types.filter { !$0.isEmpty }.sorted(), id: \.self) { type in
                    ToolFilterChip(type, selected: filters.type == type) {
                        model.filters.type = filters.type == type ? "" : type
                    }
                }
            }
            ToolFilterGroup("Provider") {
                ForEach(providers.filter { !$0.isEmpty }.sorted(), id: \.self) { provider in
                    let selected = model.source == provider || filters.provider == provider
                    ToolFilterChip(LibraryAudience.label(provider), selected: selected,
                                   product: ProviderProduct(source: provider)) {
                        model.filters.provider = ""
                        model.source = selected ? "" : provider
                    }
                }
            }
            options("Source", selection: $model.filters.origin)
            options("Status", selection: $model.filters.activation)
            scope()
            options("Authentication", selection: $model.filters.authentication)
            options("Compatibility", selection: $model.filters.compatibility)
        }
        .accessibilityIdentifier("library-filters")
        .frame(width: 120, alignment: .leading)
    }

    private func options<Value: CaseIterable & Hashable & RawRepresentable>(
        _ title: String, selection: Binding<Value?>
    ) -> some View where Value.RawValue == String {
        ToolFilterGroup(title) {
            ForEach(Array(Value.allCases), id: \.self) { option in
                ToolFilterChip(option.rawValue, selected: selection.wrappedValue == option) {
                    selection.wrappedValue = selection.wrappedValue == option ? nil : option
                }
            }
        }
    }
}

struct LibraryRecipient: View {
    let item: LibraryItem
    let model: LibraryModel
    let agents: [NativeAgent]

    private func choices(_ eligible: [NativeAgent], saved: String?) -> [AstraChoice<String?>] {
        var options = [AstraChoice(String?.none, "All matching chats")]
        for agent in eligible {
            let title = "\(agent.name) · \(LibraryAudience.label(agent.role)) · \(agent.id)"
            options.append(AstraChoice(agent.id, title))
        }
        if let saved, !eligible.contains(where: { $0.id == saved }) {
            options.append(AstraChoice(saved, "Saved chat outside current access", enabled: false))
        }
        return options
    }

    var body: some View {
        if let audience = model.selected[item.id] {
            let project = item.native == nil ? item.projectID : model.projectID
            let eligible = agents.filter {
                !$0.archived && (project == nil || $0.projectID == project)
                    && item.compatible.contains($0.provider) && audience.destinations.contains($0.provider)
                    && audience.recipients.contains($0.role)
            }
            HStack {
                Text("Agent")
                AstraPicker("Agent", selection: Binding(get: { audience.conversationID }, set: { id in
                    guard model.selected[item.id] == audience else { return }
                    var updated = audience
                    updated.conversationID = id
                    model.customize(updated, item: item)
                }), options: choices(eligible, saved: audience.conversationID))
                .accessibilityIdentifier("library-conversation-" + model.index.controlIdentity(item, projectID: model.projectID).suffix)
                .help("Limit the assignment to one agent conversation within its destination, role and project.")
            }
            .font(SettingsLayout.secondaryFont)
        }
    }
}
