import SwiftUI
import Testing
@testable import Multplx

struct NotesWidgetEditorTests {
    @Test @MainActor func editorWrapsAndKeepsReturnAndUndoLocal() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let file = NotesWidgetFile(home: root.appending(path: "Workspace"), homeID: "fixture")
        let store = WidgetNotesStore()
        let page = store.page(for: file)
        let view = HostedView(NotesWidgetContent(page: page, collapsed: false), width: 128, height: 52)
        defer { view.close() }
        try await view.wait(for: "notes") { !view.views(NSTextView.self).isEmpty }
        let editor = try #require(view.views(NSTextView.self).first)
        #expect(editor.accessibilityIdentifier() == "widget-notes-editor")
        #expect(editor.font?.familyName == "Montserrat")
        #expect(!editor.drawsBackground && editor.enclosingScrollView?.drawsBackground == false)
        #expect(editor.enclosingScrollView?.hasVerticalScroller == true)
        #expect(editor.enclosingScrollView?.hasHorizontalScroller == false)
        #expect(editor.textContainer?.widthTracksTextView == true)
        #expect(!editor.isRichText && !editor.importsGraphics)
        #expect(editor.allowsUndo)
        if #available(macOS 15, *) { #expect(editor.writingToolsBehavior == .none) }
        try #require(view.window.makeFirstResponder(editor))
        editor.insertText("first", replacementRange: NSRange(location: 0, length: 0))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(page.text == "first\n")
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: view.window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36
        ))
        NSApplication.shared.sendEvent(event)
        #expect(page.text == "first\n\n")
        #expect(editor.undoManager?.canUndo == true)
        #expect(store.finishSaving())
    }
}
