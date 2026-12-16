import SwiftUI

/// Content receives the measured space inside the frame. It never needs to
/// know where the widget is placed or read the user's layout preferences.
@MainActor struct WidgetContext {
    let workspace: Workspace
    let snapshot: PortfolioSnapshot
    let size: CGSize
    private let folded: Bool
    var collapsed: Bool { folded || size.height < 52 }
    let stale: Bool
    let expanded: Bool
    var compact: Bool { collapsed || size.width < 194 || size.height < 94 }

    typealias Inspector = @MainActor (@escaping () -> Void) -> AnyView
    let present: (@escaping Inspector) -> Void

    init(workspace: Workspace, snapshot: PortfolioSnapshot, size: CGSize, collapsed: Bool, stale: Bool, expanded: Bool = false,
         present: @escaping (@escaping Inspector) -> Void = { _ in }) {
        self.workspace = workspace
        self.snapshot = snapshot
        self.size = size
        folded = collapsed
        self.stale = stale
        self.expanded = expanded
        self.present = present
    }

    func showInspector<Detail: View>(
        @ViewBuilder _ detail: @escaping @MainActor (@escaping () -> Void) -> Detail
    ) {
        present { close in AnyView(detail(close)) }
    }
}
