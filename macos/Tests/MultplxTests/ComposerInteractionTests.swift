import SwiftUI
import Testing
@testable import Multplx

struct ComposerInteractionTests {
    @Test @MainActor func mountedComposerIgnoresInvalidInputAndRejectsRepeatReturnDuringDelivery() async throws {
        var delivered: [String] = []
        var busy: [Bool] = []
        var finished = false
        var release = false
        defer { release = true }
        let view = HostedView(MessageComposer(
            placeholder: "Reply", editorID: "reply", editorHeight: 80,
            canSend: { text, _ in !text.contains("invalid") }, onBusyChanged: { busy.append($0) },
            onSent: { finished = true }
        ) { message, files in
            delivered.append(message)
            #expect(files.isEmpty)
            while !release { try await Task.sleep(for: .milliseconds(10)) }
        }, width: 500, height: 220)
        defer { view.close() }
        try await view.wait(for: "reply field") { !view.views(NSTextView.self).isEmpty }
        let editor = try #require(view.views(NSTextView.self).first { $0.accessibilityIdentifier() == "reply" })
        let submit = #selector(NSResponder.insertNewline(_:))
        func send(_ text: String) {
            editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            editor.doCommand(by: submit)
        }
        send("   ")
        send("invalid")
        #expect(editor.string == "invalid")
        send("  First line\nSecond line  ")
        try await view.wait(for: "in-flight message") { !editor.isEditable && busy == [true] }
        let handled = editor.delegate?.textView?(editor, doCommandBy: submit)
        #expect(handled == false)
        #expect(!finished)
        release = true
        try await view.wait(for: "successful send") { editor.string.isEmpty && editor.isEditable && finished && busy.last == false }
        #expect(busy == [true, false])
        #expect(delivered == ["First line\nSecond line"])
    }
}
