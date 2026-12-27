import SwiftUI

/// A receipt is selectable, literal text. Keep destinations out of AppKit's
/// text attributes, where they can create system links or expose local paths.
struct FilePreviewReceipt: NSViewRepresentable {
    let actions: [ChatFileLinks.Action]
    private let text: String
    private let ranges: [NSRange]
    private let destinations: [URL]
    @Environment(\.openURL) private var openURL
    @Environment(\.isEnabled) private var enabled

    init(text: String) {
        // The host prefixes Branch/Base/Commit with its absolute checkout.
        // Only abbreviate that metadata line. Source retains the full receipt.
        let preview = text.replacingOccurrences(
            of: #"\n\n/[^\r\n]+(?=\nBranch [^\r\n]+\nBase [^\r\n]+\nCommit [^\r\n]+)"#,
            with: "\n\nWorkspace", options: .regularExpression)
        let displayed = ChatFileLinks.display(AttributedString(preview))
        actions = ChatFileLinks.Reading(displayed: displayed).actions
        self.text = String(displayed.characters)

        // Every occurrence is clickable, even when several have the same
        // destination and share a single keyboard action.
        var ranges = [NSRange]()
        var destinations = [URL]()
        for (url, span) in displayed.runs[AttributeScopes.FoundationAttributes.LinkAttribute.self] {
            guard let url else { continue }
            ranges.append(NSRange(span, in: displayed))
            destinations.append(url)
        }
        self.ranges = ranges
        self.destinations = destinations
    }

    func makeNSView(context: Context) -> ReceiptText {
        let view = ReceiptText(usingTextLayoutManager: false)
        view.drawsBackground = false
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.importsGraphics = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        if #available(macOS 15, *) { view.writingToolsBehavior = .none }
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.heightTracksTextView = false
        view.setAccessibilityIdentifier("file-preview-receipt-text")
        let click = ReceiptClick(target: nil, action: nil)
        click.delaysPrimaryMouseButtonEvents = true
        view.addGestureRecognizer(click)
        return view
    }

    func updateNSView(_ view: ReceiptText, context: Context) {
        view.display(text, ranges: ranges)
        view.activate = { [enabled, destinations, openURL] index in
            guard enabled, destinations.indices.contains(index) else { return }
            openURL(destinations[index])
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ReceiptText, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0,
              let container = nsView.textContainer, let layout = nsView.layoutManager else { return nil }
        container.containerSize = CGSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        return CGSize(width: width, height: ceil(layout.usedRect(for: container).height))
    }

    // Observe the actual press and release. NSTextView has its own click
    // recognizers which can supersede an NSClickGestureRecognizer after a drag.
    private final class ReceiptClick: NSGestureRecognizer {
        private var pressed: Int?

        override func canBePrevented(by other: NSGestureRecognizer) -> Bool { false }

        override func mouseDown(with event: NSEvent) {
            super.mouseDown(with: event)
            pressed = event.clickCount == 1 ? (view as? ReceiptText)?.link(at: event) : nil
            if pressed == nil { state = .failed }
        }

        override func mouseDragged(with event: NSEvent) {
            super.mouseDragged(with: event)
            // Release the original events to native text selection.
            pressed = nil
            state = .failed
        }

        override func mouseUp(with event: NSEvent) {
            super.mouseUp(with: event)
            guard let pressed, let text = view as? ReceiptText, text.link(at: event) == pressed else {
                state = .failed
                return
            }
            state = .ended
            text.activate?(pressed)
        }

        override func reset() {
            super.reset()
            pressed = nil
        }
    }

    final class ReceiptText: NSTextView {
        var activate: ((Int) -> Void)?
        private var ranges = [NSRange]()

        func display(_ text: String, ranges: [NSRange]) {
            guard string != text || self.ranges != ranges else { return }
            self.ranges = ranges
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 5
            let contents = NSMutableAttributedString(string: text, attributes: [
                .font: NSFont.astra(ofSize: 15), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph
            ])
            for range in ranges {
                contents.addAttributes([.underlineStyle: NSUnderlineStyle.single.rawValue,
                                        .cursor: NSCursor.pointingHand], range: range)
            }
            textStorage?.setAttributedString(contents)
        }

        fileprivate func link(at event: NSEvent) -> Int? {
            guard event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty,
                  let window, event.window === window, !isHiddenOrHasHiddenAncestor,
                  let layout = layoutManager, let container = textContainer else { return nil }
            let point = convert(event.locationInWindow, from: nil)
            guard visibleRect.contains(point) else { return nil }
            let position = CGPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
            let glyph = layout.glyphIndex(for: position, in: container)
            // AppKit also returns the nearest glyph for blank line endings.
            guard glyph < layout.numberOfGlyphs,
                  layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1),
                                      in: container).contains(position) else { return nil }
            let character = layout.characterIndexForGlyph(at: glyph)
            return ranges.firstIndex { NSLocationInRange(character, $0) }
        }
    }
}
