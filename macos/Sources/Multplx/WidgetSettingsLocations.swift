import SwiftUI

/// Locations with a check stay available. The remaining destinations
/// open immediately and never imply a persistent selection.
enum WidgetLocation: String, CaseIterable {
    case widget, sidebar, chat, composer
    case inspector, workspace, window

    static func supported(by item: WidgetExtensionItem) -> [Self] {
        allCases.filter { item.surfaces.contains($0.rawValue) }
    }

    var placement: WidgetPlacement? { WidgetPlacement(rawValue: rawValue) }
    var opens: Bool { placement?.opensImmediately == true }

    func selected(in item: WidgetExtensionItem) -> Bool? {
        opens ? nil : item.placements.contains(rawValue)
    }

    var label: String {
        switch self {
        case .widget: "Home"
        case .sidebar: "Thread sidebar"
        case .chat: "Chat"
        case .composer: "Composer"
        case .inspector: "Inspector"
        case .workspace: "Full workspace"
        case .window: "New window"
        }
    }

    var icon: String {
        switch self {
        case .widget: "layout-grid"
        case .sidebar: "panel-left"
        case .chat: "messages-square"
        case .composer: "square-pen"
        case .inspector: "inspect"
        case .workspace: "monitor"
        case .window: "square-arrow-out-up-right"
        }
    }

    var hint: String {
        switch self {
        case .widget: "Show this widget beside the Home graph."
        case .sidebar: "Keep this widget in the thread sidebar."
        case .chat: "Choose this widget above a conversation."
        case .composer: "Open this widget while writing a message."
        case .inspector: "Open this widget beside the current view."
        case .workspace: "Fill the workspace with this widget."
        case .window: "Open this widget in its own window."
        }
    }
}

struct WidgetMenuButton: View {
    let label, icon, hint, id: String
    var selected: Bool?
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                AstraIcon(icon, size: 15).foregroundStyle(AstraStyle.muted)
                Text(verbatim: label).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                if selected == true { AstraIcon("check", size: 14) }
            }
            .padding(.horizontal, 9).frame(minHeight: 31)
            .contentShape(Rectangle())
        }
        .astraButtonStyle(.plain).astraSelection(false).focusable().astraKeyboardFocus()
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityHint(Text(verbatim: hint))
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(selected == true ? .isSelected : [])
        .help(Text(verbatim: hint))
    }
}

struct WidgetLocationList: View {
    let item: WidgetExtensionItem
    let choose: (WidgetLocation) -> Void
    let manage: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            let supported = WidgetLocation.supported(by: item)
            let pinned = supported.filter { !$0.opens }
            let destinations = supported.filter(\.opens)
            if !pinned.isEmpty {
                section("Show in", locations: pinned)
            }
            if !destinations.isEmpty {
                section("Open in", locations: destinations)
            }
            if !supported.isEmpty { Divider().padding(.vertical, 5) }
            WidgetMenuButton(label: "Manage", icon: "sliders-horizontal",
                             hint: "Adjust layout, restore or remove this widget.", id: "widget-manage-" + item.id,
                             action: manage)
        }
    }

    private func section(_ title: String, locations: [WidgetLocation]) -> some View {
        Group {
            Text(verbatim: title).font(.astra(size: 11, weight: .semibold)).foregroundStyle(AstraStyle.muted)
                .padding(.horizontal, 9).padding(.top, 6).padding(.bottom, 3)
                .accessibilityAddTraits(.isHeader)
            ForEach(locations, id: \.self) { location in
                let id = location == .widget ? "widget-graph-" + item.id : "widget-location-" + location.rawValue
                WidgetMenuButton(label: location.label, icon: location.icon, hint: location.hint,
                                 id: id, selected: location.selected(in: item)) { choose(location) }
                    .disabled(!item.enabled)
            }
        }
    }
}
