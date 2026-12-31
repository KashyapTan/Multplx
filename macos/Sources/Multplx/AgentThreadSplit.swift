import SwiftUI

/// The workspace has already converted the proposal to logical points.
/// Docking depends on minimums, so a drag cannot hide its own divider.
struct AgentThreadLayout: Equatable {
    let threadsWidth, railWidth: CGFloat
    let threads, rail, sideChat: Bool
    let threadsDrawer, railDrawer: Bool
    var coversConversation: Bool { threadsDrawer || railDrawer }
    var interceptsEscape: Bool { sideChat || coversConversation }
    private let limits: ClosedRange<CGFloat>

    init(width: CGFloat, showThreads: Bool, showRail: Bool,
         sideChat: Bool = false, preferredWidth: CGFloat = 0, drawer: AgentThreadPanels.Drawer? = nil) {
        self.sideChat = sideChat
        let editor: CGFloat = 540
        let minimum = min(width, sideChat ? 320 : 270)
        threadsWidth = min(width, min(336, max(263, (width * 0.203).rounded())))
        // An explicit Side Chat request takes priority over the thread list.
        threads = showThreads && width - threadsWidth - 1 >= editor + (sideChat ? minimum + 1 : 0)
        let available = width - (threads ? threadsWidth + 1 : 0) - editor - 1
        rail = (sideChat || showRail) && available >= minimum
        threadsDrawer = !threads && drawer == .threads
        railDrawer = !rail && (sideChat || drawer == .rail)
        limits = minimum...(rail ? available : max(minimum, width - 40))
        let automatic = sideChat ? min(460, max(380, (width * 0.30).rounded())) : min(340, (width * 0.211).rounded())
        let preferred = preferredWidth.isFinite && preferredWidth > 0 ? preferredWidth : automatic
        railWidth = min(limits.upperBound, max(minimum, preferred))
    }

    func resized(by translation: CGFloat) -> CGFloat {
        min(limits.upperBound, max(limits.lowerBound, (railWidth - translation).rounded()))
    }
}

extension View {
    /// A hidden container can still expose disabled AppKit children under
    /// the window's accessibility group. Drop its children and identifier
    /// together while keeping the SwiftUI subtree mounted. Apply only to
    /// individual panes. Grouping the entire split can hide the rows of
    /// otherwise visible scroll views from accessibility.
    func agentPanelCovered(_ covered: Bool, identifier: String) -> some View {
        disabled(covered)
            .allowsHitTesting(!covered)
            .accessibilityElement(children: covered ? .ignore : .contain)
            .accessibilityIdentifier(covered ? "" : identifier)
            // AppKit can still return the ignored group for a center hit.
            // Prefer the visible controls whenever their frames overlap.
            .accessibilitySortPriority(covered ? 0 : 1)
            .accessibilityHidden(covered)
    }
}

/// Preview movement locally. Only commit the final width to defaults.
/// Keep the panel in one slot as the window crosses the drawer threshold.
struct AgentThreadSplit<Content: View, Panel: View>: View {
    let layout: AgentThreadLayout
    let dismiss: () -> Void
    @Binding var preferredWidth: Int
    @ViewBuilder let content: Content
    @ViewBuilder let panel: Panel

    @Namespace private var space
    @GestureState private var translation: CGFloat? = nil
    @FocusState private var focused: Bool
    @State private var hovering = false

    var body: some View {
        let width = layout.resized(by: translation ?? 0)
        ZStack(alignment: .trailing) {
            content
                .padding(.trailing, layout.rail ? width + 1 : 0)
                .disabled(layout.railDrawer)
                .allowsHitTesting(!layout.railDrawer)
                .accessibilityHidden(layout.railDrawer)
            if layout.railDrawer { AstraModalBackdrop(close: dismiss) }
            if layout.rail || layout.railDrawer {
                panel
                    .frame(width: width)
                    .clipped()
                    .overlay(alignment: .leading) {
                        if !layout.threadsDrawer { divider(width).offset(x: -6) }
                    }
            }
        }
        .coordinateSpace(name: space)
    }

    private func move(_ distance: CGFloat) {
        let width = layout.resized(by: distance)
        if width != layout.railWidth { preferredWidth = Int(width.rounded()) }
    }

    private func divider(_ width: CGFloat) -> some View {
        let highlighted = focused || hovering || translation != nil
        return Rectangle()
            .fill(highlighted ? AstraStyle.muted : AstraStyle.line)
            .frame(width: highlighted ? 2 : 1)
            .frame(width: 11)
            .background(ColumnResizeCursor().allowsHitTesting(false))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            // Measure against the stable, unscaled split, never the moving edge.
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(space))
                .updating($translation) { value, delta, _ in delta = value.translation.width }
                .onEnded { move($0.translation.width) })
            .focusable().astraKeyboardFocus()
            .focused($focused)
            .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
                move(key.key == .leftArrow ? -16 : 16)
                return .handled
            }
            .onKeyPress(.escape, phases: .down) { key in
                // Leave live drag cancellation to the gesture. The drawer
                // already handles Escape through its own backdrop.
                guard focused, layout.sideChat, layout.rail, !layout.threadsDrawer,
                      translation == nil, key.modifiers.isEmpty else { return .ignored }
                dismiss()
                return .handled
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Resize right panel")
            .accessibilityValue("\(Int(width)) points")
            .accessibilityIdentifier("agent-rail-divider")
            .accessibilitySortPriority(1)
            .accessibilityAdjustableAction { direction in move(direction == .increment ? -16 : 16) }
            .help("Drag or use the left and right arrow keys to resize")
    }
}

private struct ColumnResizeCursor: NSViewRepresentable {
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) {}

    final class Surface: NSView {
        override func resetCursorRects() {
            if #available(macOS 15, *) { addCursorRect(bounds, cursor: .columnResize) }
            else { addCursorRect(bounds, cursor: .resizeLeftRight) }
        }
    }
}
