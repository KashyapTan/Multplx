import SwiftUI

/// Register the presenter and the floating content as a single cancel
/// target. SwiftUI still supplies native positioning, focus and dismissal.
private struct AstraPopover<Item: Identifiable, Panel: View>: ViewModifier {
    @Binding var item: Item?
    let edge: Edge
    let panel: (Item) -> Panel
    var menuKey: ((NSEvent) -> Bool)?
    @State private var layer = AstraModalMonitor(.popover)

    func body(content: Content) -> some View {
        let selection = $item
        return content
            .background {
                if item != nil {
                    AstraModalAnchor(popover: layer, menuKey: menuKey) { selection.wrappedValue = nil }
                        .accessibilityHidden(true)
                }
            }
            .popover(item: selection, arrowEdge: edge) { current in
                panel(current)
                    .background(AstraModalAnchor(popover: layer, surface: true).accessibilityHidden(true))
            }
    }
}

private enum AstraPopoverFlag: Identifiable {
    case visible
    var id: Self { self }
}

extension View {
    package func astraPopover<Panel: View>(
        isPresented: Binding<Bool>, arrowEdge: Edge = .top, @ViewBuilder content: @escaping () -> Panel
    ) -> some View {
        let item = Binding<AstraPopoverFlag?>(
            get: { isPresented.wrappedValue ? .visible : nil },
            set: { isPresented.wrappedValue = $0 != nil }
        )
        return astraPopover(item: item, arrowEdge: arrowEdge) { _ in content() }
    }

    package func astraPopover<Item: Identifiable, Panel: View>(
        item: Binding<Item?>, arrowEdge: Edge = .top, menuKey: ((NSEvent) -> Bool)? = nil,
        @ViewBuilder content: @escaping (Item) -> Panel
    ) -> some View {
        modifier(AstraPopover(item: item, edge: arrowEdge, panel: content, menuKey: menuKey))
    }
}
