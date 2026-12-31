import SwiftUI

private struct AskInSideChat: EnvironmentKey {
    static var defaultValue: ((String) -> Void)? { nil }
}

extension EnvironmentValues {
    var askInSideChat: ((String) -> Void)? {
        get { self[AskInSideChat.self] }
        set { self[AskInSideChat.self] = newValue }
    }
}

/// Apply the same inline formatting as ChatMarkdown, starting with the
/// displayed text only. TextKit must never receive a hidden link destination.
struct AnswerTextStyle: Equatable {
    let size: CGFloat
    let lineSpacing: CGFloat
    let ink: ChatRGB?
    var semibold = false
    var fixedColumns = false

    @MainActor func render(_ displayed: AttributedString) -> NSMutableAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        let color = ink.map { NSColor($0.color) } ?? .labelColor
        let result = NSMutableAttributedString()
        for run in displayed.runs {
            let intent = run[AttributeScopes.FoundationAttributes.InlinePresentationIntentAttribute.self] ?? []
            let weight: NSFont.Weight = intent.contains(.stronglyEmphasized) ? .bold : (semibold ? .semibold : .regular)
            var font = fixedColumns ? NSFont.monospacedSystemFont(ofSize: size, weight: weight)
                : NSFont.astra(ofSize: size, weight: weight)
            if intent.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: color, .paragraphStyle: paragraph
            ]
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let color = run.swiftUI.backgroundColor { attributes[.backgroundColor] = NSColor(color) }
            if let tip = run[AttributeScopes.AppKitAttributes.ToolTipAttribute.self] { attributes[.toolTip] = tip }
            result.append(NSAttributedString(string: String(displayed.characters[run.range]), attributes: attributes))
        }
        return result
    }
}

struct AnswerSelection {
    let text: String
    let line: CGRect
    private weak var source: NSTextView?
    private let range: NSRange

    @MainActor init?(in view: NSTextView) {
        let range = view.selectedRange()
        guard view.window?.firstResponder === view, view.selectedRanges.count == 1,
              range.length > 0, let span = Range(range, in: view.string),
              let layout = view.layoutManager, let container = view.textContainer else { return nil }
        let text = String(view.string[span])
        guard text.contains(where: { !$0.isWhitespace }) else { return nil }
        let glyph = layout.glyphIndexForCharacter(at: NSMaxRange(range) - 1)
        guard glyph < layout.numberOfGlyphs else { return nil }
        let rect = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        self.line = rect.offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
        self.text = text
        self.range = range
        self.source = view
    }

    @MainActor var isCurrent: Bool {
        guard let source, source.window != nil, !source.isHiddenOrHasHiddenAncestor,
              source.selectedRanges.count == 1, source.selectedRange() == range,
              let span = Range(range, in: source.string) else { return false }
        return source.string[span] == text
    }

    @MainActor func ask(_ action: (String) -> Void) {
        guard isCurrent, let source, source.window?.firstResponder === source else { return }
        action(text)
    }
}

struct ChatAnswerText: View {
    let displayed: AttributedString
    let style: AnswerTextStyle
    @State private var selection: AnswerSelection?
    @Environment(\.activeChatMessage) private var active

    var body: some View {
        ChatSelectableText(displayed, style: style) { value in
            if value != nil { active.wrappedValue = nil }
            selection = value
        }
        .alignmentGuide(.firstTextBaseline) { _ in NSFont.astra(ofSize: style.size).ascender }
        .anchorPreference(key: AnswerSelectionAnchor.self, value: .bounds) { bounds in
            selection.map { .init(bounds: bounds, selection: $0) }
        }
        .preference(key: ChatRowInteraction.self, value: selection != nil)
    }
}

/// Position in the viewport so the selection action can extend beyond a
/// one-line answer without moving the message or getting clipped by a row.
struct AnswerSelectionAnchor: PreferenceKey {
    struct Item {
        let bounds: Anchor<CGRect>
        let selection: AnswerSelection
        var rowEnd: Anchor<CGPoint>?
        var transcript: Anchor<CGRect>?
    }

    static var defaultValue: Item? { nil }
    static func reduce(value: inout Item?, nextValue: () -> Item?) {
        if let item = nextValue() { value = item }
    }

    static let size: CGFloat = 30

    static func position(for line: CGRect, in viewport: CGSize, rowEnd: CGFloat? = nil,
                         transcript: CGRect? = nil) -> CGPoint? {
        guard line.intersects(CGRect(origin: .zero, size: viewport)) else { return nil }
        let radius = size / 2
        let offset = radius + 4
        let x = min(max(radius, line.midX), viewport.width - radius)

        // Prefer the empty space below the last line. Use the actual content
        // edge, including any pending cards, before the reader fills its frame.
        if let transcript, abs(transcript.maxY - line.maxY) <= size {
            let below = max(transcript.maxY, line.maxY) + offset
            if below + radius <= viewport.height { return CGPoint(x: x, y: below) }
        }
        // Keep the action close to the highlight and clear of the scrollbar.
        if let rowEnd, rowEnd >= line.maxX, rowEnd - line.maxX <= 2 * size,
           rowEnd + offset + radius <= min(viewport.width, transcript?.maxX ?? viewport.width),
           line.midY >= radius, line.midY + radius <= viewport.height {
            return CGPoint(x: rowEnd + offset, y: line.midY)
        }
        let above = line.minY - offset
        let y = above >= radius ? above : min(line.maxY + offset, viewport.height - radius)
        return CGPoint(x: x, y: y)
    }
}

struct AnswerSelectionButton: View {
    let item: AnswerSelectionAnchor.Item
    let ask: (String) -> Void

    var body: some View {
        GeometryReader { proxy in
            let block = proxy[item.bounds]
            let line = item.selection.line.offsetBy(dx: block.minX, dy: block.minY)
            let edge = item.rowEnd.map { proxy[$0].x }
            let transcript = item.transcript.map { proxy[$0] }
            if let point = AnswerSelectionAnchor.position(for: line, in: proxy.size, rowEnd: edge, transcript: transcript) {
                SelectionAction { item.selection.ask(ask) }
                    .frame(width: AnswerSelectionAnchor.size, height: AnswerSelectionAnchor.size)
                    .astraControlHover()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .background(ChatMessageHitArea(action: nil))
                    .shadow(color: .black.opacity(0.18), radius: 4, y: 1)
                    .position(point)
            }
        }
    }
}

/// Keep the selection active while AppKit tracks the press. Taking focus
/// on mouse-down would remove the floating button before mouse-up.
private struct SelectionAction: NSViewRepresentable {
    let action: () -> Void

    final class Control: NSButton {
        var ask: (() -> Void)?
        @objc func invoke() { ask?() }

        override func accessibilityPerformPress() -> Bool {
            guard isEnabled, window != nil, !isHiddenOrHasHiddenAncestor else { return false }
            return sendAction(action, to: target)
        }
    }

    func makeNSView(context: Context) -> Control {
        let button = Control(frame: .zero)
        button.focusRingType = .none
        button.refusesFirstResponder = true
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.image = AstraResources.icon("side-chat")
        button.toolTip = "Ask in Side Chat (⇧⌘S)"
        button.setAccessibilityElement(true)
        button.setAccessibilityRole(.button)
        button.setAccessibilityLabel("Ask in Side Chat")
        button.setAccessibilityIdentifier("chat-selection-ask")
        button.target = button
        button.action = #selector(Control.invoke)
        return button
    }

    func updateNSView(_ button: Control, context: Context) {
        button.ask = action
    }
}
