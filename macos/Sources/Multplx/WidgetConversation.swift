import ScrollChrome
import SwiftUI

private enum WidgetConversationVisibility: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var widgetConversationVisible: Bool {
        get { self[WidgetConversationVisibility.self] }
        set { self[WidgetConversationVisibility.self] = newValue }
    }
}

extension Workspace {
    func conversationWidgets(_ placement: WidgetPlacement) -> [WidgetExtensionItem] {
        guard widgetSurfacesAvailable, !filePreviews.isPresented, !findingAgent,
              providerReviewTarget == nil, !widgets.extensions.items.isEmpty else { return [] }
        return widgets.extensions.items.filter { $0.mounted(on: placement.rawValue) }
    }
}

struct WidgetConversationPicker: View {
    let items: [WidgetExtensionItem]
    let placement: WidgetPlacement
    @Binding var selection: String?

    static func titles(_ items: [WidgetExtensionItem]) -> [String: String] {
        let counts = Dictionary(grouping: items, by: \.name).mapValues(\.count)
        var result = [String: String]()
        for item in items {
            result[item.id] = counts[item.name] == 1 ? item.name : item.name + " · " + item.id
        }
        return result
    }

    var body: some View {
        let titles = Self.titles(items)
        let name = selection.flatMap { titles[$0] }
        let title = placement == .sidebar && name == nil ? "Sidebar widgets" : placement.label
        let options = items.map { item in
            AstraMenuItem(titles[item.id] ?? item.name, selected: selection == item.id,
                          id: "widget-choose-" + placement.rawValue + "-" + item.id) {
                selection = item.id
            }
        }
        AstraMenu(title, value: name, items: options) {
            HStack(spacing: 6) {
                AstraIcon("layout-grid", size: 15)
                if placement != .sidebar || name != nil {
                    Text(verbatim: name ?? "Chat widgets").font(.astra(size: 12, weight: .semibold)).lineLimit(1)
                    AstraIcon("chevron-down", size: 11)
                }
            }.padding(.horizontal, 6).frame(height: 28)
        }
        .help(Text(verbatim: name ?? title))
        .accessibilityIdentifier("widget-choose-" + placement.rawValue)
    }
}

/// Keep the selector outside the web content. Closing the panel only
/// drops its slot and leaves the transcript and native editor in place.
struct WidgetConversationPanel: View {
    let workspace: Workspace
    let placement: WidgetPlacement
    let items: [WidgetExtensionItem]
    @Binding var selection: String?
    let close: () -> Void

    var body: some View {
        let current = items.first { $0.id == selection }
        VStack(spacing: 0) {
            HStack {
                if items.count == 1, let current {
                    Text(verbatim: current.name).font(.astra(.headline)).lineLimit(1)
                } else {
                    WidgetConversationPicker(items: items, placement: placement, selection: $selection)
                }
                Spacer(minLength: 4)
                if current != nil {
                    AstraIconButton(placement == .sidebar ? "Return to Tasks and Git" : "Close widget",
                                    icon: "x", action: close)
                        .accessibilityIdentifier("widget-close-" + placement.rawValue)
                }
            }.padding(.horizontal, 12).frame(height: 34)
            if let current {
                WidgetSingleCanvas(workspace: workspace, item: current, placement: placement)
                    .frame(maxHeight: placement == .chat ? 168 : .infinity)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
            }
        }
        .background(AstraStyle.rail)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("widget-panel-" + placement.rawValue)
    }
}

struct WidgetChatPanel: View {
    let workspace: Workspace
    @State private var selection: String?
    @Environment(\.widgetConversationVisible) private var visible

    var body: some View {
        let items = workspace.conversationWidgets(.chat)
        if visible, !items.isEmpty {
            WidgetConversationPanel(workspace: workspace, placement: .chat, items: items, selection: $selection) {
                selection = nil
            }
            .onChange(of: items.map(\.id)) { _, ids in
                if let selection, !ids.contains(selection) { self.selection = nil }
            }
        }
    }
}

struct WidgetComposerControl: View {
    let workspace: Workspace
    let editorID: String
    @Binding var presented: Bool
    @State private var selection: String?
    @Environment(\.widgetConversationVisible) private var visible
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let items = workspace.conversationWidgets(.composer)
        if visible, !items.isEmpty {
            AstraIconButton("Composer widgets", icon: "layout-grid", size: ComposerMetrics.iconSize,
                            minimumTarget: ComposerMetrics.controlSize, targetWidth: ComposerMetrics.iconTargetWidth,
                            selected: presented) {
                if !items.contains(where: { $0.id == selection }) { selection = items.first?.id }
                presented.toggle()
            }
            .accessibilityIdentifier(editorID + "-widgets")
            .astraPopover(isPresented: $presented, arrowEdge: .bottom) {
                if enabled, let selection, items.contains(where: { $0.id == selection }) {
                    WidgetConversationPanel(workspace: workspace, placement: .composer,
                                            items: items, selection: $selection) { presented = false }
                        .modifier(WidgetReviewLayer(workspace: workspace, origin: .composer(selection)))
                        .frame(width: 370, height: 252)
                }
            }
            .onChange(of: enabled && items.contains { $0.id == selection }) { _, current in
                if !current { presented = false }
            }
            .onDisappear { presented = false }
        }
    }
}
