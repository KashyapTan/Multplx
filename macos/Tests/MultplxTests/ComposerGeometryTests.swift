import SwiftUI
import Testing
@testable import Multplx

@MainActor
struct ComposerGeometryTests {
    @Test(arguments: ["chat-composer", "worker-composer"])
    func promptKeepsTypedQuotesAndDashes(_ identifier: String) throws {
        let draft = MessageDraft()
        let view = HostedView(MessageComposer(placeholder: "Message", editorID: identifier,
                                              retainedDraft: draft) { _, _ in
            Issue.record("Typing punctuation submitted the prompt")
        }, width: 424, height: 110)
        defer { view.close() }
        let editor = try #require(view.views(NSTextView.self).first { $0.accessibilityIdentifier() == identifier })
        try #require(view.window.makeFirstResponder(editor))
        #expect(!editor.isAutomaticQuoteSubstitutionEnabled)
        #expect(!editor.isAutomaticDashSubstitutionEnabled)

        // Deliver individual key events, not a pasted or assigned string.
        let keys: [(String, UInt16)] = [("'", 39), ("x", 7), ("'", 39), (" ", 49),
                                        ("-", 27), ("-", 27), ("x", 7), (" ", 49)]
        for (character, code) in keys {
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber,
                context: nil, characters: character, charactersIgnoringModifiers: character,
                isARepeat: false, keyCode: code))
            editor.keyDown(with: key)
        }
        #expect(editor.string == "'x' --x ")
        #expect(draft.text == editor.string)
        editor.insertText("“quoted” — ‘verbatim’", replacementRange: editor.selectedRange())
        #expect(draft.text == "'x' --x “quoted” — ‘verbatim’")
    }

    @Test(arguments: [NSScroller.Style.overlay, .legacy])
    func editorTracksViewportOnFocusTypingAndResize(_ style: NSScroller.Style) async throws {
        _ = NSApplication.shared
        let draft = MessageDraft()
        let bounds = NSRect(x: 0, y: 0, width: 992, height: 420)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let host = NSHostingView(rootView: MessageComposer(
            placeholder: "Message the orchestrator", editorID: "chat-composer", focusOnAppear: true,
            retainedDraft: draft
        ) { _, _ in Issue.record("Unexpected submission") }.chatConversationColumn())
        window.contentView = host
        host.frame = bounds
        func findEditor(_ view: NSView) -> NSTextView? {
            if let editor = view as? NSTextView { return editor }
            for child in view.subviews {
                if let editor = findEditor(child) { return editor }
            }
            return nil
        }
        host.layoutSubtreeIfNeeded()
        let editor = try #require(findEditor(host))
        let scroll = try #require(editor.enclosingScrollView)
        scroll.scrollerStyle = style
        func check(_ stage: String) async throws {
            await Task.yield()
            host.layoutSubtreeIfNeeded()
            let clip = scroll.contentView
            let ax = editor.accessibilityFrame()
            let center = scroll.convert(scroll.bounds, to: host).midX
            #expect(abs(center - host.bounds.midX) < 1, "Column shifted during \(stage)")
            #expect(abs(editor.frame.width - clip.bounds.width) < 1, "Document width during \(stage)")
            #expect(abs(ax.width - clip.bounds.width) < 1, "Accessibility width during \(stage)")
            #expect(abs(clip.bounds.minX) < 1, "Scrolled sideways during \(stage)")
            let proposed = clip.bounds.offsetBy(dx: 90, dy: 0)
            #expect(abs(clip.constrainBoundsRect(proposed).minX) < 1, "Unexpected horizontal range during \(stage)")
            let container = try #require(editor.textContainer)
            #expect(abs(container.containerSize.width - clip.bounds.width) < 1)
        }
        try await check("open")
        // The first level spans the full column, above both groups of controls.
        let column = ChatReadingWidth.comfortable.maximum
        #expect(abs(scroll.frame.width - (column - 2 * (8 + 6))) < 1)
        #expect(abs(scroll.frame.height - 28) < 1)
        #expect(editor.font?.pointSize == 13)
        #expect(editor.font?.familyName == "Montserrat")
        // Recreate the stale document width reported by XCTest on first launch.
        editor.setFrameSize(NSSize(width: scroll.contentView.bounds.width + 180, height: editor.frame.height))
        try await check("oversized document proposal")
        #expect(window.makeFirstResponder(editor))
        try await check("focus")
        editor.insertText("Check the dates.", replacementRange: NSRange(location: 0, length: 0))
        try await check("typing")
        editor.insertText(String(repeating: "W", count: 1800), replacementRange: NSRange(location: 0, length: 0))
        editor.scrollRangeToVisible(editor.selectedRange())
        try await check("long input")
        #expect(editor.frame.height > scroll.contentView.bounds.height)
        #expect(abs(scroll.frame.height - 108) < 1)
        let digest = String(repeating: "a", count: 64)
        draft.attachments = [ChatAttachment(reference: "skill_\(digest)_\(digest)_release_notes"),
                             ChatAttachment(reference: "att_sample")]
        try await check("attachments")
        for width: CGFloat in [396, 1280, 542, 992] {
            window.setContentSize(NSSize(width: width, height: bounds.height))
            host.layoutSubtreeIfNeeded()
            editor.scrollRangeToVisible(editor.selectedRange())
            try await check("resize with attachments")
            #expect(abs(host.bounds.width - width) < 1)
        }
    }
}
