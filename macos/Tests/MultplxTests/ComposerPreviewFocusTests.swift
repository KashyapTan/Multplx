import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct ComposerPreviewFocusTests {
    @Test(arguments: [false, true])
    func draftImagePreviewRestoresTypingAfterCloseAndEscape(focusRootBeforeEscape: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let home = root.appending(path: "Workspace")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let note = root.appending(path: "note.txt")
        try Data("Fixture invoice notes.\n".utf8).write(to: note)
        let files = ChatAttachmentStore(home: home)
        let attachments = try [files.importAttachment(.file(note)),
                               files.importAttachment(.image(ChatImageFixture.raster()))]
        let host = NativeHostStore(home: home, transport: NativePortfolioPeer())
        let store = PortfolioStore(host: host)
        await store.refresh()
        let previews = FilePreviewNavigation()
        let draft = MessageDraft()
        draft.attachments = attachments
        var deliveries = [String]()
        let content = VStack {
            Spacer()
            MessageComposer(placeholder: "Message", editorID: "chat-composer", retainedDraft: draft) { text, files in
                #expect(files == attachments)
                deliveries.append(text)
            }
        }
        .background(AstraPresentationFocus(onMount: { previews.focus.anchor = $0 }).allowsHitTesting(false))
        .filePreviewLayer(previews, store: store, host: host, scale: 1)
        .environment(host)
        .environment(\.accessibilityEnabled, true)
        let view = HostedView(content, width: 920, height: 640)
        defer { view.close() }
        let window = view.window
        func input() -> NSTextView? {
            view.views(NSTextView.self).first { $0.accessibilityIdentifier() == "chat-composer" }
        }
        try await view.wait(for: "draft") { input()?.isEditable == true }
        let editor = try #require(input())
        try #require(window.makeFirstResponder(editor))
        for escape in [false, true] {
            try await view.clickButton("Preview Pasted Image.png")
            try await view.wait(for: "image overlay") {
                !editor.isEditable && view.views(MediaCanvasView.self).contains {
                    $0.accessibilityIdentifier() == "attachment-image-preview"
                }
            }

            if escape {
                // Exercise both ordinary Escape and the system's fallback
                // to the window content view while the editor is disabled.
                if focusRootBeforeEscape {
                    try #require(window.makeFirstResponder(view.host))
                    try #require(window.firstResponder === window.contentView)
                }
                let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
                try #require(AstraModalMonitor.route(event))
            } else {
                try await view.clickButton("Close preview")
            }
            try await view.wait(for: "return to the draft after dismissal") {
                !previews.isPresented && editor.isEditable && window.firstResponder === editor
            }
            #expect(input() === editor && editor.string.isEmpty)
            #expect(draft.attachments == attachments && deliveries.isEmpty)
        }
        // Exercise native text paste on whichever view actually owns input.
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        try #require(board.setString("Composer root attachment test", forType: .string))
        let responder = try #require(window.firstResponder as? NSTextView)
        try #require(responder.readSelection(from: board, type: .string))
        responder.insertNewlineIgnoringFieldEditor(nil)
        responder.insertText("Second line", replacementRange: responder.selectedRange())
        let request = "Composer root attachment test\nSecond line"
        #expect(draft.text == request)
        responder.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await view.wait(for: "sent") { draft.text.isEmpty && draft.attachments.isEmpty }
        #expect(deliveries == [request])
    }

    @Test func aNewEditorKeepsFocusWhileThePreviewDismisses() async throws {
        let view = HostedView(Color.clear)
        defer { view.close() }
        let original = NSTextView(frame: CGRect(x: 0, y: 0, width: 200, height: 50))
        let other = NSTextView(frame: CGRect(x: 0, y: 60, width: 200, height: 50))
        view.host.addSubview(original)
        view.host.addSubview(other)
        let focus = WorkspaceOverlayFocus()
        focus.anchor = view.host
        try #require(view.window.makeFirstResponder(original))
        focus.remember()
        try #require(view.window.makeFirstResponder(view.host))
        focus.restore()
        try #require(view.window.makeFirstResponder(other))
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(view.window.firstResponder === other)
    }
}
