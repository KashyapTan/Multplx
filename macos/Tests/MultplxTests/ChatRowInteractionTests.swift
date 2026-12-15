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
    enum Reader: CaseIterable, Sendable { case home, transcript, otherCompact }

    @Test(arguments: Reader.allCases) @MainActor
    func onlyHomeBoxesConsecutiveRepliesAndKeepsThemStableWhileStreaming(reader: Reader) async throws {
        let compact = reader != .transcript
        let home = reader == .home
        let work = ChatTurnActivity.begin("tool", at: nil)
        let prompt = ChatMessage(id: "p", role: .user, text: "Check the import.\nStart with timing.")
        let first = ChatMessage(id: "a", role: .assistant, text: "First result.\n\nMore detail.", turnID: "p")
        var next = ChatMessage(id: "b", role: .assistant, text: "Second result.", turnID: "p")

        func transcript(_ reply: ChatMessage) -> some View {
            let messages = [prompt, work.row, first, reply]
            let visible = compact ? ChatTranscript.recent(messages) : messages
            return VStack(alignment: .leading, spacing: compact ? 3 : 20) {
                ForEach(ChatMessageGroup.rows(visible)) { group in
                    ChatMessageView(group: group, assistant: "Orchestrator",
                                    openConversation: compact ? {} : nil, homeStrip: home) { EmptyView() }
                }
            }
            .frame(width: 370, height: 420, alignment: .topLeading)
            .chatMessageSurface(compact: compact)
        }

        let view = HostedView(transcript(next), width: 370, height: 420)
        defer { view.close() }
        func frame(_ area: NSView) -> CGRect { area.convert(area.bounds, to: view.host) }
        func messages() -> [ChatMessageHitArea.Area] {
            view.views(ChatMessageHitArea.Area.self).filter { $0.action != nil }
                .sorted { frame($0).minY < frame($1).minY }
        }
        // The work disclosure has no reply panel. Paragraphs share one.
        try await view.wait(for: "three messages") { messages().count == 3 }
        let original = messages()
        let boxes = original.map(frame)
        #expect(boxes[0].minX > boxes[1].minX)
        if home {
            #expect(boxes[0].width < boxes[1].width)
            #expect(boxes[1].width == 370)
            #expect(boxes[2].minY - boxes[1].maxY == 3)
            #expect(boxes[2].width == boxes[1].width)
        } else {
            // Standalone readers retain their natural text width.
            #expect(boxes[1].width < 370)
            #expect(boxes[2].width < 370)
        }
        #expect(boxes[1].maxY < boxes[2].minY)
        if compact {
            #expect(boxes[1].height == 20)
            #expect(boxes[1].height == boxes[2].height)
        } else {
            #expect(boxes[1].height > boxes[2].height)
        }

        next.text += " More text arrived in the same message.\n\nThe import completed successfully."
        view.host.rootView = transcript(next)
        view.host.layoutSubtreeIfNeeded()
        let updated = messages()
        try #require(updated.count == 3)
        #expect(original[1] === updated[1])
        #expect(original[2] === updated[2])
        #expect(frame(updated[1]) == boxes[1])
        #expect(frame(updated[2]).origin == boxes[2].origin)
        if home { #expect(frame(updated[2]).width == boxes[2].width) }
        if compact {
            #expect(frame(updated[2]).height == boxes[2].height)
        } else {
            #expect(frame(updated[2]).height > boxes[2].height)
        }
    }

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
        try await view.wait(for: "message areas") { view.views(ChatMessageHitArea.Area.self).count == 6 }
        let areas = view.views(ChatMessageHitArea.Area.self)
        let frames = areas.map { $0.convert($0.bounds, to: view.host) }.sorted { $0.minY < $1.minY }
        let prompt = try #require(frames.dropFirst().first)
        try view.clickMessage(CGPoint(x: prompt.midX, y: prompt.midY))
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
