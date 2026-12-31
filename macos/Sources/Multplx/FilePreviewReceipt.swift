import SwiftUI

/// A receipt is selectable, literal text. Keep destinations out of AppKit's
/// text attributes, where they can create system links or expose local paths.
struct FilePreviewReceipt: View {
    let actions: [ChatFileLinks.Action]
    private let displayed: AttributedString

    init(text: String) {
        // The host prefixes Branch/Base/Commit with its absolute checkout.
        // Only abbreviate that metadata line. Source retains the full receipt.
        let preview = text.replacingOccurrences(
            of: #"\n\n/[^\r\n]+(?=\nBranch [^\r\n]+\nBase [^\r\n]+\nCommit [^\r\n]+)"#,
            with: "\n\nWorkspace", options: .regularExpression)
        displayed = ChatFileLinks.display(AttributedString(preview))
        actions = ChatFileLinks.Reading(displayed: displayed).actions
    }

    var body: some View { ChatSelectableText(displayed) }
}

/// Both receipts and assistant answers route links through the app. Never put
/// a URL into TextKit, where Copy or a system action could expose its path.
struct ChatSelectableText: NSViewRepresentable {
    private let displayed: AttributedString
    private let ranges: [NSRange]
    private let destinations: [URL]
    private let style: AnswerTextStyle?
    private let selection: ((AnswerSelection?) -> Void)?
    @Environment(\.openURL) private var openURL
    @Environment(\.isEnabled) private var enabled

    init(_ displayed: AttributedString, style: AnswerTextStyle? = nil,
         selection: ((AnswerSelection?) -> Void)? = nil) {
        self.displayed = displayed
        self.style = style
        self.selection = selection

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

    func makeNSView(context: Context) -> TextView {
        let view = TextView(usingTextLayoutManager: false)
        view.focusRingType = .none
        view.drawsBackground = false
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = style != nil
        view.importsGraphics = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        if #available(macOS 15, *) { view.writingToolsBehavior = .none }
        // SwiftUI owns the frame. If TextKit grows the view during a sizing
        // proposal, width tracking resets the container to the old frame width
        // (initially zero) and the parent can cache an empty paragraph.
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.heightTracksTextView = false
        view.setAccessibilityIdentifier(style == nil ? "file-preview-receipt-text" : "chat-answer-text")
        if style != nil { view.observeSelection() }
        return view
    }

    func updateNSView(_ view: TextView, context: Context) {
        view.display(displayed, style: style, ranges: ranges, enabled: enabled)
        // The reader disables the transcript but leaves its native text mounted.
        // Keep observing selection loss while the action itself is unavailable.
        view.selection = selection
        view.ask = enabled && selection != nil ? context.environment.askInSideChat : nil
        view.activate = { [enabled, destinations, openURL] index in
            guard enabled, destinations.indices.contains(index) else { return }
            openURL(destinations[index])
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TextView, context: Context) -> CGSize? {
        let proposed = proposal.width ?? .infinity
        guard let container = nsView.textContainer, let layout = nsView.layoutManager else { return nil }
        if style == nil && (!proposed.isFinite || proposed <= 0) { return nil }
        let width = proposed.isFinite ? max(1, proposed) : CGFloat.greatestFiniteMagnitude
        container.containerSize = CGSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        // After attachment, usedRect can include the empty space to the
        // right of the last glyph. Keep short answers and link hit areas tight.
        var fitted = CGSize(width: width, height: ceil(used.height))
        if style != nil {
            let glyphs = layout.glyphRange(for: container)
            let ink = layout.boundingRect(forGlyphRange: glyphs, in: container)
            fitted.width = min(width, ceil(ink.maxX))
        }
        return fitted
    }

    // NSTextView may track mouse-up inside mouseDown. Arm a local observer only
    // for the lifetime of an eligible press, before any recognizer starts tracking.
    private final class LinkClick: NSGestureRecognizer, NSGestureRecognizerDelegate {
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
                  let text = view as? TextView, let window = text.window,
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
                  let text = view as? TextView else { return false }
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
            guard follow, !pressed.dragged, let text = view as? TextView,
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

    final class TextView: NSTextView {
        var selection: ((AnswerSelection?) -> Void)?
        var ask: ((String) -> Void)?
        private var displayed: AttributedString?
        private var style: AnswerTextStyle?

        var activate: ((Int) -> Void)?
        private var ranges = [NSRange]()
        private lazy var click = LinkClick(target: nil, action: nil)

        // A SwiftUI shortcut on the floating button can retain the previous
        // range after Select All. Read the focused answer at key-down instead.
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if let ask, event.type == .keyDown, event.charactersIgnoringModifiers?.lowercased() == "s",
               event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .shift],
               let current = AnswerSelection(in: self) {
                if !event.isARepeat { current.ask(ask) }
                return true
            }
            return super.performKeyEquivalent(with: event)
        }

        func observeSelection() {
            NotificationCenter.default.addObserver(self, selector: #selector(selectionChanged),
                                                   name: NSTextView.didChangeSelectionNotification, object: self)
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if !ranges.isEmpty, newWindow !== window { click.cancel() }
            super.viewWillMove(toWindow: newWindow)
        }

        @objc private func selectionChanged() {
            guard selection != nil else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                selection?(AnswerSelection(in: self))
            }
        }

        override func becomeFirstResponder() -> Bool {
            let focused = super.becomeFirstResponder()
            if focused, selectedRange().length > 0 { selectionChanged() }
            return focused
        }

        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            if resigned { selectionChanged() }
            return resigned
        }

        override func setFrameSize(_ newSize: NSSize) {
            let resized = frame.width != newSize.width
            super.setFrameSize(newSize)
            if resized, selection != nil, selectedRange().length > 0 { selectionChanged() }
        }

        func display(_ displayed: AttributedString, style: AnswerTextStyle?, ranges: [NSRange], enabled: Bool) {
            if !ranges.isEmpty || !self.ranges.isEmpty {
                if !enabled || self.displayed != displayed { click.cancel() }
                if click.view == nil {
                    click.delegate = click
                    click.delaysPrimaryMouseButtonEvents = true
                    addGestureRecognizer(click)
                }
                let clickable = enabled && !ranges.isEmpty
                if click.isEnabled != clickable { click.isEnabled = clickable }
            }
            guard self.displayed != displayed || self.style != style else { return }
            self.displayed = displayed
            self.style = style
            self.ranges = ranges
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 5
            let contents = style?.render(displayed) ?? NSMutableAttributedString(string: String(displayed.characters), attributes: [
                .font: NSFont.astra(ofSize: 15), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph
            ])
            for range in ranges {
                contents.addAttributes([.underlineStyle: NSUnderlineStyle.single.rawValue,
                                        .cursor: NSCursor.pointingHand], range: range)
            }
            if selectedRange().length > 0 { setSelectedRange(NSRange(location: 0, length: 0)) }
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
