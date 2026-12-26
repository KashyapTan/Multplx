import AppKit
import SwiftUI
import Testing
@testable import Multplx

private final class RowFrames {
    var frames: [String: CGRect] = [:]
    var actions = Set<String>()
    subscript(_ id: String) -> CGRect { frames[id] ?? .zero }
}

/// AppKit can stop the current run loop when a selection gesture posts an
/// event. In SwiftPM that loop normally drives async main, so a stop can
/// exit the helper before Swift Testing writes its results. Keep this
/// gesture on the original test task and give it a local loop to stop.
@MainActor final class PromptTrackingLoop {
    private var drained: CheckedContinuation<Void, Never>?

    func run(_ interaction: () async throws -> Void) async throws {
        await withCheckedContinuation { entered in
            // Start outside a main-queue job so the loop can service async UI work.
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    entered.resume()
                    // A stop ends a turn of event processing. Never retry the test.
                    while self.drained == nil { CFRunLoopRun() }
                    self.drained?.resume()
                }
            }
        }
        let result: Result<Void, Error>
        do {
            try await interaction()
            result = .success(())
        } catch {
            result = .failure(error)
        }
        // The interaction's defers have run. Return to Swift Testing only
        // after the local loop unwinds, including on the throwing path.
        await withCheckedContinuation { finished in
            drained = finished
            CFRunLoopStop(CFRunLoopGetMain())
        }
        try result.get()
    }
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

    @Test func homeIncludesTheFirstBodyLineAfterShortHeadings() {
        let source = "Available to borrow:\r\n \r\n- **Tea for Two** [1 copy](https://example.invalid/G12)\n- An Atlas of Tides"
        let reply = ChatMessage(id: "a", role: .assistant, text: source)
        let preview = reply.homeAnswerPreview
        #expect(String(preview.characters) == "Available to borrow: Tea for Two 1 copy…")
        #expect(preview.runs.contains { $0.inlinePresentationIntent == .stronglyEmphasized })
        #expect(preview.runs.contains { $0.link?.absoluteString == "https://example.invalid/G12" })
        #expect(String(reply.answerPreview.characters) == "Available to borrow:…")
        #expect(ChatMessageGroup(first: reply).copyText == source)

        func home(_ text: String) -> String {
            String(ChatMessage(id: "a", role: .assistant, text: text).homeAnswerPreview.characters)
        }
        #expect(home("## Summary\n\nAll 12 tests passed.\n") == "Summary · All 12 tests passed.")
        #expect(home("**Status**\nReady") == "Status · Ready")
        #expect(home("**Status:**\n\n") == "Status:")
        #expect(home("One test failed.\nMore details") == "One test failed.…")
        #expect(home("A longer introduction that fills the line:\nMore details") ==
                "A longer introduction that fills the line:…")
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

    @Test func compactAnswerKeepsMarkdownLinksAndOpensTheFullReaderOnlyOnRequest() async throws {
        try await PromptTrackingLoop().run { try await compactAnswerInteraction() }
    }

    private func compactAnswerInteraction() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let raw = "**Review** [the plan](https://example.invalid/plan)\nNext steps"
        let row = ChatMessage(id: "answer", role: .assistant, text: raw, model: "recorded")
        let preview = row.answerPreview
        #expect(String(preview.characters) == "Review the plan…")
        #expect(preview.runs.contains { $0[AttributeScopes.FoundationAttributes.LinkAttribute.self]?.absoluteString == "https://example.invalid/plan" })
        var opened = false
        let group = try #require(ChatMessageGroup.rows([row]).first)
        let view = HostedView(ChatMessageView(group: group, assistant: "Orchestrator", pasteboard: board,
                                              openConversation: { opened = true }) { EmptyView() }
            .chatMessageSurface(compact: true)
            .frame(maxWidth: .infinity, maxHeight: .infinity), width: 396, height: 240)
        defer { view.close() }
        func tray() -> NSView? {
            view.views(ChatMessageHitArea.Area.self).first { $0.action == nil }
        }
        try await view.wait(for: "message") { !view.views(ChatMessageHitArea.Area.self).isEmpty }
        #expect(tray() == nil)
        try view.clickMessage(CGPoint(x: 16, y: 120))
        try await view.wait(for: "answer tray") { tray() != nil }
        let panel = try #require(tray())
        let frame = panel.convert(panel.bounds, to: view.host)
        #expect(frame.maxY <= 110)
        try view.clickMessage(CGPoint(x: frame.maxX - 66, y: frame.midY))
        try await view.wait(for: "raw Markdown") { board.string(forType: .string) == raw }
        #expect(!opened)
        try view.clickMessage(CGPoint(x: frame.maxX - 23, y: frame.midY))
        try await view.wait(for: "open full conversation") { opened && tray() == nil }
    }

    @Test func promptsAndActionTraysToggleIndependentlyWithAnExactCopy() async throws {
        phase("entering tracking loop")
        try await PromptTrackingLoop().run { try await promptInteraction() }
        phase("left tracking loop after cleanup")
    }

    /// Keep CI progress visible even if the helper exits before flushing xUnit.
    private func phase(_ step: StaticString) {
        guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else { return }
        try? FileHandle.standardError.write(contentsOf: Data("Chat disclosure — \(step)\n".utf8))
    }

    private func promptInteraction() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let prompt = "  Compare these approaches.\nWhich one should we use?\n"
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
                        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("rows")) }) {
                            frames.frames["controls"] = $0
                        }
                        .onAppear { frames.actions.insert(row.id) }
                        .onDisappear { frames.actions.remove(row.id) }
                }
                // Keep the named origin for clicking, but compare the local
                // size. Converting both edges and subtracting can change the
                // reported height by one ULP when a preceding row moves.
                .onGeometryChange(for: CGRect.self, of: { geometry in
                    CGRect(origin: geometry.frame(in: .named("rows")).origin, size: geometry.size)
                }) {
                    frames.frames[row.id] = $0
                }
            }
        }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .chatMessageSurface().coordinateSpace(name: "rows"), width: 490, height: 720)
        defer { view.close() }
        func click(_ id: String, right: CGFloat) throws {
            let frame = frames[id]
            try view.clickMessage(CGPoint(x: frame.maxX - right, y: frame.minY + 23))
        }
        try await view.wait(for: "message frames") { frames.frames.count == 3 }
        phase("mounted")
        let first = frames["1"].height
        let last = frames["3"].height
        #expect(first < 60)
        #expect(last > first) // Failed status stays visible.
        #expect(frames.actions.isEmpty)
        try click("1", right: 19)
        try await view.wait(for: "first prompt") { frames["1"].height > first + 10 }
        #expect(frames["3"].height == last)
        try click("3", right: 19)
        try await view.wait(for: "second prompt") { frames["3"].height > last + 10 }
        try click("1", right: 19)
        try await view.wait(for: "collapse first") { frames["1"].height == first }
        #expect(frames["3"].height > last + 10)
        phase("starting selection drag")
        try view.clickMessage(CGPoint(x: 310, y: 23), draggingTo: CGPoint(x: 393, y: 23))
        await Task.yield()
        #expect(frames.actions.isEmpty)
        phase("opening actions after drag")
        try click("1", right: 125)
        try await view.wait(for: "prompt actions") { frames.actions == ["1"] && frames["controls"].width > 0 }
        // Metadata floats independently without changing the scroll position.
        #expect(frames["1"].height == first)
        let controls = frames["controls"]
        try view.click(CGPoint(x: controls.minX - 32, y: controls.midY))
        try await view.wait(for: "original prompt") { board.string(forType: .string) == prompt }
        phase("copied prompt to private pasteboard")
        try click("1", right: 125)
        try await view.wait(for: "tray closed") { frames.actions.isEmpty && frames["1"].height == first }
        #expect(rows[1].copy(to: board))
        #expect(board.string(forType: .string) == response)
    }
}
