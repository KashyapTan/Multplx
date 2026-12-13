import SwiftUI
import Testing
@testable import Multplx

extension NativeSessionTests {
    @Test @MainActor func mountedComposerCompletesProviderCommandsAndRetriesFailedSubmissions() async throws {
        var executed: [String] = []
        var discoveries: Set<String> = []
        let slash = ComposerSlashContext(provider: .codex, capabilities: {
            discoveries.insert("native")
            return NativeSlashCapabilities(sessionID: "fixture", version: nil, commands: [
                SlashSuggestion(name: "inspect", detail: "Inspect a file", inputHint: "path"),
                SlashSuggestion(name: "status")
            ])
        }, consoleCommands: {
            discoveries.insert("console")
            return [SlashSuggestion(name: "status", consoleOnly: true), SlashSuggestion(name: "resume", consoleOnly: true)]
        }, terminalSuggestions: false, sourceID: UUID()) { invocation in
            executed.append(invocation.text)
            if executed.count == 1 { throw ChatFailure.unavailable("Fixture rejected command") }
            return .completed()
        }
        var hasDraft = false
        let view = HostedView(MessageComposer(
            placeholder: "Send", editorID: "commands", focusOnAppear: true, slash: slash,
            layout: .primary(nil), onDraftStateChanged: { hasDraft = $0 }
        ) { _, _ in Issue.record("Slash commands must never be delivered as chat messages") },
        width: 500, height: 340)
        defer { view.close() }
        func field() -> NSTextView? {
            view.views(NSTextView.self).first { $0.accessibilityIdentifier() == "commands" }
        }
        try await view.wait(for: "composer focus") { field() != nil && view.window.firstResponder === field() }
        let editor = try #require(field())
        func enter(_ value: String) {
            editor.insertText(value, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        }
        func menu() -> NSScrollView? {
            view.views(NSScrollView.self).first { $0 !== editor.enclosingScrollView }
        }
        func command(_ selector: Selector) throws {
            let handled = editor.delegate?.textView?(editor, doCommandBy: selector)
            try #require(handled == true)
        }
        enter("/")
        try await view.wait(for: "merged suggestions") {
            discoveries.count == 2 && hasDraft && menu()?.frame.height == 3 * 26
        }
        try command(#selector(NSResponder.moveUp(_:)))
        try command(#selector(NSResponder.insertTab(_:)))
        try await view.wait(for: "provider console completion") { editor.string == "/resume" }
        try command(#selector(NSResponder.cancelOperation(_:)))
        try await view.wait(for: "dismissed commands") { menu() == nil }
        #expect(editor.string == "/resume")
        #expect(executed.isEmpty)

        enter("/ins")
        try await view.wait(for: "one matching command") { menu()?.frame.height == 26 }
        try command(#selector(NSResponder.moveDown(_:)))
        try command(#selector(NSResponder.insertNewline(_:)))
        try await view.wait(for: "argument placeholder") { editor.string == "/inspect " }
        #expect(executed.isEmpty)
        enter("/inspect two words")
        try command(#selector(NSResponder.insertNewline(_:)))
        try await view.wait(for: "rejected command") { executed.count == 1 && editor.isEditable }
        #expect(editor.string == "/inspect two words")
        #expect(hasDraft)
        try command(#selector(NSResponder.insertNewline(_:)))
        try await view.wait(for: "completed command") { editor.string.isEmpty && !hasDraft }
        #expect(executed == ["/inspect two words", "/inspect two words"])
    }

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
