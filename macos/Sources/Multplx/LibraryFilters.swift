import SwiftUI

struct LibraryFilterMenu: View {
    @Bindable var model: LibraryModel

    var body: some View {
        let types = model.index.types
        let active = model.filters != LibraryFilters()
        Menu(active ? "Filtered" : "Filters") {
            Menu("Provider") {
                Picker("Provider", selection: $model.filters.provider) {
                    Text("All providers").tag("")
                    ForEach(LibraryAudience.providers, id: \.self) { Text(LibraryAudience.label($0)).tag($0) }
                }.pickerStyle(.inline)
            }
            options("Source", selection: $model.filters.origin)
            Menu("Type") {
                Picker("Type", selection: $model.filters.type) {
                    Text("All types").tag("")
                    ForEach(types, id: \.self) { Text($0).tag($0) }
                    if !model.filters.type.isEmpty && !types.contains(model.filters.type) {
                        Text(model.filters.type).tag(model.filters.type)
                    }
                }.pickerStyle(.inline)
            }
            options("Activation", selection: $model.filters.activation)
            options("Authentication", selection: $model.filters.authentication)
            options("Compatibility", selection: $model.filters.compatibility)
            Divider()
            Button("Reset filters") { model.filters = LibraryFilters(); model.source = "" }
        }
        .menuStyle(.borderlessButton).fixedSize()
        .accessibilityIdentifier("library-filters")
    }

    private func options<Value: CaseIterable & Hashable & RawRepresentable>(
        _ title: String, selection: Binding<Value?>
    ) -> some View where Value.RawValue == String {
        Menu(title) {
            Picker(title, selection: selection) {
                Text("All").tag(Value?.none)
                ForEach(Array(Value.allCases), id: \.self) { Text($0.rawValue).tag(Optional($0)) }
            }.pickerStyle(.inline)
        }
    }
}

struct LibraryRecipient: View {
    let item: LibraryItem
    let model: LibraryModel
    let agents: [NativeAgent]

    var body: some View {
        if let audience = model.selected[item.id] {
            let project = item.native == nil ? item.projectID : model.projectID
            let eligible = agents.filter {
                !$0.archived && (project == nil || $0.projectID == project)
                    && item.compatible.contains($0.provider) && audience.destinations.contains($0.provider)
                    && audience.recipients.contains($0.role)
            }
            Picker("Agent", selection: Binding(get: { audience.conversationID }, set: { id in
                var updated = audience
                updated.conversationID = id
                model.customize(updated, item: item)
            })) {
                Text("All matching chats").tag(String?.none)
                ForEach(eligible) { agent in
                    Text("\(agent.name) · \(LibraryAudience.label(agent.role)) · \(agent.id)").tag(Optional(agent.id))
                }
                if let id = audience.conversationID, !eligible.contains(where: { $0.id == id }) {
                    Text("Saved chat outside current access").tag(Optional(id))
                }
            }
            .accessibilityIdentifier("library-conversation-" + item.name)
            .help("Limit the assignment to one agent conversation within its destination, role and project.")
        }
    }
}
