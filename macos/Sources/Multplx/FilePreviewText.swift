import SwiftUI

/// One selectable, unmodified string, including tabs, leading spaces and
/// original line endings. Let AppKit lay out long documents incrementally.
struct FilePreviewText: NSViewRepresentable {
    let text: String
    let line: Int?
    let prose: Bool
    var selectable = true

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollablePlainDocumentContentTextView()
        scroll.focusRingType = .none
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.installAstraScrollers()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.focusRingType = .none
        view.drawsBackground = false
        view.isEditable = false
        view.isSelectable = selectable
        view.isRichText = false
        view.importsGraphics = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        if #available(macOS 15, *) { view.writingToolsBehavior = .none }
        view.textContainerInset = NSSize(width: 24, height: 24)
        view.isHorizontallyResizable = false
        view.textContainer?.widthTracksTextView = true
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = prose ? 6 : 3
        let font = prose ? NSFont.astra(ofSize: 16) : .monospacedSystemFont(ofSize: 14, weight: .regular)
        view.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph
        ]))
        view.setAccessibilityIdentifier("file-preview-text")
        view.setAccessibilityLabel(prose ? "Plain text" : "Source")
        if let line, let range = Self.lineRange(line, in: text) {
            view.textStorage?.addAttribute(.backgroundColor, value: NSColor.selectedTextBackgroundColor, range: range)
            DispatchQueue.main.async { [weak view] in
                guard let view, view.window != nil else { return }
                view.scrollRangeToVisible(range)
            }
        }
        return scroll
    }

    // A new request creates a new view. Layout and theme updates must not
    // reset an existing selection or the reader's scroll position.
    func updateNSView(_ scroll: NSScrollView, context: Context) {}

    /// NSTextView ranges are UTF-16. A CRLF pair counts as one boundary.
    static func lineRange(_ line: Int, in text: String) -> NSRange? {
        guard line > 0 else { return nil }
        let content = text as NSString
        var number = 1
        var start = 0
        while start < content.length {
            var end = 0, bodyEnd = 0
            content.getLineStart(nil, end: &end, contentsEnd: &bodyEnd, for: NSRange(location: start, length: 0))
            if number == line { return NSRange(location: start, length: bodyEnd - start) }
            number += 1
            start = end
        }
        return nil
    }
}
