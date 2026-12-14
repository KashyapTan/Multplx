import AppKit
import SwiftUI
import Testing
@testable import Multplx

private final class RowFrames {
    var frames: [String: CGRect] = [:]
    var actions = Set<String>()
    subscript(_ id: String) -> CGRect { frames[id] ?? .zero }
}

@Suite(.serialized) @MainActor struct ChatDisclosureTests {
    @Test func perMessageMetadataSurvivesSettingsChangesAndMissingFactsStayMissing() throws {
        let bytes = Data(#"[{"id":"a","role":"user","text":"What changed?","status":"sent","timestamp_ms":1800000000123},{"id":"b","role":"assistant","text":"Tests","status":"completed","actual_model":"exact-model","timestamp_ms":1800000005123},{"id":"c","role":"assistant","text":"Earlier","status":"completed"}]"#.utf8)
        var agent = ChatFixture.agent()
        agent.messages = try JSONDecoder().decode([NativeMessage].self, from: bytes)
        agent.actualModel = "current-model"
        agent.requestedModel = "requested-model"
        let rows = ChatTranscript.rows(for: agent)
        #expect(rows.map(\.model) == [nil, "exact-model", nil])
        #expect(rows.map(\.timestamp) == [Date(timeIntervalSince1970: 1_800_000_000.123),
                                         Date(timeIntervalSince1970: 1_800_000_005.123), nil])
        #expect(ChatMessageGroup.rows(rows).count == 3)
    }

    @Test func promptPreviewLeavesSourceUntouchedAndReadingWidthsStayBounded() {
        let original = " \n  Header\r\n\n**Keep verbatim**\n  "
        let message = ChatMessage(id: "a", role: .user, text: original, status: "uncertain")
        #expect(message.promptPreview == "Header…")
        #expect(message.needsAttention)
        #expect(ChatMessageGroup.rows([message]).first?.copyText == original)
        #expect(ChatReadingWidth.allCases.allSatisfy { $0.maximum <= 900 })
        #expect(ChatPromptLayout.inset(width: 300) < 16)
        #expect(ChatPromptLayout.inset(width: 740) > 80)
    }

    @Test func narrowReaderWrapsLongTokensAndCode() async throws {
        let token = String(repeating: "abc123", count: 42)
        let raw = "https://example.invalid/path/" + token
        let code = "```"
        let frames = RowFrames()
        let view = HostedView(ScrollView {
            ChatMarkdown(source: raw + "\n\n" + code + "swift\n" + token + "\n" + code, size: 18)
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
                    frames.frames["answer"] = $0
                }
        }, width: 310, height: 400)
        defer { view.close() }
        try await view.wait(for: "wrapped answer") { frames["answer"].height > 0 }
        #expect(frames["answer"].width <= 310)
        #expect(frames["answer"].height > 310)
    }

    @Test func promptsAndActionTraysToggleIndependentlyWithAnExactCopy() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let prompt = "  Compare these approaches.\nWhich one should we ship?\n"
        let response = "**Recommendation**\n\nUse the smaller change.\n"
        let messages = [ChatMessage(id: "1", role: .user, text: prompt),
                        ChatMessage(id: "2", role: .assistant, text: response, model: "verified-model"),
                        ChatMessage(id: "3", role: .user, text: "Why?\nWhat about the other option?\nExplain the tradeoff.", status: "failed")]
        let rows = ChatMessageGroup.rows(messages)
        let frames = RowFrames()
        let view = HostedView(VStack(spacing: 18) {
            ForEach(rows) { row in
                ChatMessageView(group: row, assistant: "Reviewer", pasteboard: board) {
                    ChatMessageActions(message: row.first, unavailable: nil) { _ in Issue.record("Unexpected replay") }
                        .onAppear { frames.actions.insert(row.id) }
                        .onDisappear { frames.actions.remove(row.id) }
                }
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("rows")) }) {
                    frames.frames[row.id] = $0
                }
            }
        }.coordinateSpace(name: "rows")
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading), width: 490, height: 720)
        defer { view.close() }
        func click(_ id: String, right: CGFloat) throws {
            let frame = frames[id]
            try view.click(CGPoint(x: frame.maxX - right, y: frame.minY + 23))
        }
        try await view.wait(for: "message frames") { frames.frames.count == 3 }
        let first = frames["1"].height
        let last = frames["3"].height
        #expect(first < 60)
        #expect(last > first) // Failed status stays visible.
        #expect(frames.actions.isEmpty)
        try click("1", right: 55)
        try await view.wait(for: "first prompt") { frames["1"].height > first + 10 }
        #expect(frames["3"].height == last)
        try click("3", right: 55)
        try await view.wait(for: "second prompt") { frames["3"].height > last + 10 }
        try click("1", right: 55)
        try await view.wait(for: "collapse first") { frames["1"].height == first }
        #expect(frames["3"].height > last + 10)
        try click("1", right: 23)
        try await view.wait(for: "prompt actions") { frames.actions == ["1"] && frames["1"].height > first }
        let frame = frames["1"]
        try view.click(CGPoint(x: frame.maxX - 71, y: frame.maxY - 13))
        try await view.wait(for: "original prompt") { board.string(forType: .string) == prompt }
        try click("1", right: 23)
        try await view.wait(for: "tray closed") { frames.actions.isEmpty && frames["1"].height == first }
        #expect(rows[1].copy(to: board))
        #expect(board.string(forType: .string) == response)
    }
}
