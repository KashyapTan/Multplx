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
        view.installClickHandler()
        return view
    }

    func updateNSView(_ view: ReceiptText, context: Context) {
        view.display(text, ranges: ranges, enabled: enabled)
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

    // NSTextView may track mouse-up inside mouseDown. Arm a local observer only
    // for the lifetime of an eligible press, before any recognizer starts tracking.
    private final class ReceiptClick: NSGestureRecognizer, NSGestureRecognizerDelegate {
        private var pressed: (index: Int, timestamp: TimeInterval, dragged: Bool)?
        private var monitor: Any?
        private var fallback: Task<Void, Never>?

        override func canBePrevented(by other: NSGestureRecognizer) -> Bool { false }

        func gestureRecognizer(_ recognizer: NSGestureRecognizer,
                               shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
            arm(event)
        }

        private func arm(_ event: NSEvent) -> Bool {
            cancel()
            guard event.type == .leftMouseDown, event.clickCount == 1,
                  let text = view as? ReceiptText, let window = text.window,
                  let index = text.link(at: event) else { return false }
            pressed = (index, event.timestamp, false)
            for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(windowLost(_:)),
                                                       name: name, object: window)
            }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) {
                [weak self] event in
                self?.observe(event)
                return event
            }
            return true
        }

        private func matches(_ event: NSEvent) -> Bool {
            guard let pressed, !pressed.dragged, event.type == .leftMouseUp, event.timestamp >= pressed.timestamp,
                  let text = view as? ReceiptText else { return false }
            return text.link(at: event) == pressed.index
        }

        private func observe(_ event: NSEvent) {
            switch event.type {
            case .leftMouseDragged:
                pressed?.dragged = true
            case .leftMouseUp:
                guard fallback == nil else { return }
                let follow = matches(event)
                // Give the ordinary mouseUp path first chance to consume the release.
                fallback = Task { @MainActor [weak self] in
                    if !Task.isCancelled { self?.finish(follow: follow) }
                }
            default:
                // Let the new press enter AppKit's normal hit-testing path.
                cancel()
            }
        }

        private func finish(follow: Bool) {
            guard let pressed else { return }
            cancel()
            // A native tracker already took the release. Replaying its delayed
            // down to NSTextView would start a second wait for that same release.
            if state == .possible { state = .ended }
            guard follow, !pressed.dragged, let text = view as? ReceiptText,
                  text.window != nil, !text.isHiddenOrHasHiddenAncestor else { return }
            text.activate?(pressed.index)
        }

        @objc private func windowLost(_ notification: Notification) { finish(follow: false) }

        func cancel() {
            guard pressed != nil else { return }
            pressed = nil
            fallback?.cancel()
            fallback = nil
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
                NotificationCenter.default.removeObserver(self, name: name, object: view?.window)
            }
        }

        override func mouseDown(with event: NSEvent) {
            super.mouseDown(with: event)
            // A previous synchronous tracker may have kept the stream open.
            if pressed?.timestamp != event.timestamp, !arm(event) { state = .failed }
        }

        override func mouseDragged(with event: NSEvent) {
            super.mouseDragged(with: event)
            cancel()
            state = .failed
        }

        override func mouseUp(with event: NSEvent) {
            super.mouseUp(with: event)
            finish(follow: matches(event))
        }

        @available(macOS 26.0, *)
        override func mouseCancelled(with event: NSEvent) {
            super.mouseCancelled(with: event)
            cancel()
        }

        override func reset() {
            super.reset()
            if fallback == nil { cancel() }
        }
    }

    final class ReceiptText: NSTextView {
        var activate: ((Int) -> Void)?
        private var ranges = [NSRange]()
        private let click = ReceiptClick(target: nil, action: nil)

        func installClickHandler() {
            click.delegate = click
            click.delaysPrimaryMouseButtonEvents = true
            addGestureRecognizer(click)
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window { click.cancel() }
            super.viewWillMove(toWindow: newWindow)
        }

        func display(_ text: String, ranges: [NSRange], enabled: Bool) {
            if !enabled { click.cancel() }
            if click.isEnabled != enabled { click.isEnabled = enabled }
            guard string != text || self.ranges != ranges else { return }
            click.cancel()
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
