import SwiftUI

enum WorkspaceToolbarLayout {
    static let actionWidth: CGFloat = 36
    static let actionHeight: CGFloat = 32
    static let trailingInset: CGFloat = 8
    // AppKit insets primary actions by 8 pt on macOS 26 and 4 pt on macOS 27.
    static var toolbarTrailingPadding: CGFloat {
        if #available(macOS 27, *) { return trailingInset - 4 }
        return 0
    }
    static let cornerRadius: CGFloat = 8
    static let chatHeaderHeight: CGFloat = 47
}

/// Keep Inbox centered while leaving the toolbar usable on smaller displays.
struct OrbitHeaderLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let available = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        return CGSize(width: available ?? sizes.reduce(16) { $0 + $1.width },
                      height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let brand = subviews[0], inbox = subviews[1], actions = subviews[2]
        let half = inbox.sizeThatFits(.unspecified).width / 2
        let leading = bounds.minX + brand.sizeThatFits(.unspecified).width + half + 8
        let trailing = bounds.maxX - actions.sizeThatFits(.unspecified).width - half - 8
        let center = min(max(bounds.midX, leading), trailing)
        brand.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .unspecified)
        inbox.place(at: CGPoint(x: center, y: bounds.midY), anchor: .center, proposal: .unspecified)
        actions.place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
    }
}

struct WorkspaceToolbarButton: View {
    let symbol: String
    let label: String
    var help: String? = nil
    var count = 0
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @Environment(AstraInputMode.self) private var input: AstraInputMode?
    @FocusState private var focused: Bool
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            AstraIcon(symbol, size: 18)
                .overlay(alignment: .topTrailing) {
                    if count > 0 {
                        Text(count > 99 ? "99+" : String(count))
                            .font(.astra(size: 8, weight: .semibold).monospacedDigit())
                            .fixedSize()
                            .offset(x: 8, y: -5)
                            .accessibilityHidden(true)
                    }
                }
                .frame(width: WorkspaceToolbarLayout.actionWidth, height: WorkspaceToolbarLayout.actionHeight)
                .background {
                    RoundedRectangle(cornerRadius: WorkspaceToolbarLayout.cornerRadius)
                        .fill(.primary.opacity(isEnabled && focused && (input ?? .shared).keyboard ? 0.10 : 0))
                        .transaction { $0.animation = nil }
                        .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(AstraControlAppearance.hoverOpacity(enabled: isEnabled, hovered: hovered,
                                                     increasedContrast: contrast == .increased))
        .background { ToolbarPointer(hovered: $hovered).allowsHitTesting(false).accessibilityHidden(true) }
        .astraKeyboardFocus()
        .focused($focused)
        .help(help ?? label)
        .accessibilityLabel(label)
        .astraRenderTrace(.icon)
        .accessibilityValue(count > 0 ? String(count) : "")
    }
}

/// Home can stop receiving SwiftUI hover events after a sheet closes.
/// Observe entry and exit only. The button still owns clicks, focus and accessibility.
private struct ToolbarPointer: NSViewRepresentable {
    @Binding var hovered: Bool

    func makeNSView(context: Context) -> Target {
        let target = Target()
        target.setAccessibilityElement(false)
        target.addTrackingArea(NSTrackingArea(rect: .zero,
            options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect], owner: target))
        return target
    }

    func updateNSView(_ target: Target, context: Context) {
        target.changed = { hovered = $0 }
    }

    final class Target: NSView {
        var changed: ((Bool) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func mouseEntered(with event: NSEvent) { changed?(true) }
        override func mouseExited(with event: NSEvent) { changed?(false) }
    }
}

struct SidebarToggle: View {
    let scope: String
    @Binding var visible: Bool

    var body: some View {
        WorkspaceToolbarButton(symbol: visible ? "panel-left" : "panel-left-open",
                               label: visible ? "Hide sidebar" : "Show sidebar") {
            visible.toggle()
        }
        .keyboardShortcut("s", modifiers: [.command, .control])
        .accessibilityIdentifier("\(scope)-sidebar-toggle")
    }
}

struct WorkspaceBrand: View {
    let scope: String

    var body: some View {
        // At 28 pt the SVG's 224-unit canvas has a 21 pt mark and 12.5 pt capitals.
        Image(nsImage: AppBrand.horizontal)
            .renderingMode(.template)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(height: 28)
            .fixedSize()
            .accessibilityLabel("Multplx")
            .accessibilityIdentifier("\(scope)-brand-title")
    }
}

struct SidebarHeading: View {
    let scope: String
    @Binding var visible: Bool

    var body: some View {
        HStack {
            WorkspaceBrand(scope: scope)
            Spacer()
            SidebarToggle(scope: scope, visible: $visible)
                .foregroundStyle(AstraStyle.muted)
        }
        .padding(.leading, 12)
        // Both the toggle and the hierarchy button sit 24 pt from the split.
        .padding(.trailing, 24 - WorkspaceToolbarLayout.actionWidth / 2)
    }
}

struct WorkspaceZoom {
    static let levels = Array(stride(from: 80, through: 130, by: 10))

    mutating func set(_ value: Int) {
        if Self.levels.contains(value) { percent = value }
    }
    private(set) var percent = 100
    var scale: CGFloat { CGFloat(percent) / 100 }
    var canIncrease: Bool { percent < 130 }
    var canDecrease: Bool { percent > 80 }

    func minimumContentSize(in available: CGSize?) -> CGSize {
        let ideal = CGSize(width: 850 * scale, height: 540 * scale)
        guard let available else { return ideal }
        return CGSize(width: min(ideal.width, available.width), height: min(ideal.height, available.height))
    }

    mutating func increase() { if canIncrease { percent += 10 } }
    mutating func decrease() { if canDecrease { percent -= 10 } }
    mutating func reset() { percent = 100 }
}

extension View {
    func workspaceScale(_ scale: CGFloat) -> some View {
        modifier(ZoomedWorkspace(scale: scale))
    }
}

private struct ZoomedWorkspace: ViewModifier {
    @Environment(\.displayScale) private var displayScale
    let scale: CGFloat

    func body(content: Content) -> some View {
        WorkspaceScale(scale: scale) {
            content
                .environment(\.displayScale, displayScale * scale)
                .modifier(WorkspaceDrawingScale(zoom: scale))
                .geometryGroup()
                .scaleEffect(scale)
        }
    }
}

/// Propose a logical viewport before scaling. This keeps the editor, scroll views
/// and toolbar hit targets inside the window, including when zooming out.
private struct WorkspaceScale: Layout {
    let scale: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width.map { $0 / scale },
                                                            height: proposal.height.map { $0 / scale }))
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center,
                          proposal: ProposedViewSize(width: bounds.width / scale, height: bounds.height / scale))
    }
}
