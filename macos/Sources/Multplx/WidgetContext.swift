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

    // Resolve collisions across the session, before a widget filters its rows.
    // Join once by exact target so a stale widget cannot label another attempt.
    var distinctThreadTitles: [NativeTarget: String] {
        snapshot.tasks.reduce(into: [:]) { titles, task in
            if task.threadSuffix != nil, let target = task.nativeTarget {
                titles[target] = task.threadTitle
            }
        }
    }

    struct Inspector {
        let style: WidgetInspectorStyle
        let content: @MainActor (@escaping () -> Void) -> AnyView

        @MainActor func callAsFunction(_ close: @escaping () -> Void) -> AnyView { content(close) }
    }

    let present: (Inspector) -> Void

    init(workspace: Workspace, snapshot: PortfolioSnapshot, size: CGSize, collapsed: Bool, stale: Bool, expanded: Bool = false,
         present: @escaping (Inspector) -> Void = { _ in }) {
        self.workspace = workspace
        self.snapshot = snapshot
        self.size = size
        folded = collapsed
        self.stale = stale
        self.expanded = expanded
        self.present = present
    }

    func showInspector<Detail: View>(
        style: WidgetInspectorStyle = .sidebar,
        @ViewBuilder _ detail: @escaping @MainActor (@escaping () -> Void) -> Detail
    ) {
        present(Inspector(style: style) { close in AnyView(detail(close)) })
    }
}
