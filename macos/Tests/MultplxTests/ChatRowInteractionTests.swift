import SwiftUI
import Testing
@testable import Multplx

/// Stand in for the edit popover without opening a panel outside the hidden test window.
private struct DraftProbe: View {
    @State private var draft = ""
    var body: some View {
        TextEditor(text: $draft)
            .frame(width: 180, height: 40)
            .preference(key: ChatRowInteraction.self, value: !draft.isEmpty)
    }
}

@Suite(.serialized) struct ChatRowInteractionTests {
    @Test @MainActor func chatRowsKeepExpandedWorkAndDraftWhenAnotherTurnArrives() async throws {
        var work = ChatTurnActivity.begin("build", at: nil)
        work.add(.init(id: "tool", kind: .command, title: "Command", detail: "swift test",
                       output: "All tests passed.", status: .completed))
        work.finish(.completed, at: nil)
        var messages = [ChatMessage(id: "answer", role: .assistant, text: "Done", activity: work)]
        messages += (1...5).map { ChatMessage(id: "m\($0)", role: .user, text: "Request \($0)") }

        func transcript(_ rows: [ChatMessage]) -> some View {
            VStack(alignment: .leading, spacing: 24) {
                ChatMessageRows(messages: rows, lazyHistorySpacing: 24) { message in
                    if message.id == "m1" { DraftProbe() }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .chatMessageSurface()
        }
        let view = HostedView(transcript(messages), width: 760, height: 1050)
        defer { view.close() }
        func editor() -> NSTextView? { view.views(NSTextView.self).first { $0.isEditable } }
        // Open the first prompt's details to mount the edit probe.
        try view.clickMessage(CGPoint(x: 692, y: 89))
        try await view.wait(for: "draft editor") { editor() != nil }
        let draft = try #require(editor())
        func editorY() -> CGFloat {
            view.host.layoutSubtreeIfNeeded()
            return draft.convert(draft.bounds, to: view.host).minY
        }
        let collapsed = editorY()
        try view.click(CGPoint(x: 32, y: 15))
        try await view.wait(for: "expanded turn") { editorY() > collapsed + 20 }
        let expanded = editorY()
        try view.click(CGPoint(x: 85, y: 46))
        try await view.wait(for: "command details") { editorY() > expanded + 20 }
        let detailed = editorY()
        draft.insertText("Keep my edit", replacementRange: NSRange(location: 0, length: 0))
        try await view.wait(for: "draft entered") { draft.string == "Keep my edit" }
        await Task.yield()

        // Both interactive rows cross the measured tail. Inactive rows must still
        // become lazy, even when the user leaves a disclosure open for many turns.
        messages += (6...100).map { ChatMessage(id: "m\($0)", role: .user, text: "Request \($0)") }
        view.host.rootView = transcript(Array(messages.prefix(8)))
        view.host.layoutSubtreeIfNeeded()
        try #require(editor() === draft)
        #expect(draft.string == "Keep my edit")
        #expect(abs(editorY() - detailed) < 1)
        let groups = ChatMessageGroup.rows(messages)
        let sections = ChatRowSections(groups: groups, retained: [groups[0].id, "m1"])
        #expect(sections.recent.count == 8)
        let visible = sections.recent.flatMap { [$0.id] + $0.history.map(\.id) }
        #expect(visible == groups.map(\.id))
    }
}
