import SwiftUI
import Testing
@testable import Multplx

@Suite(.serialized) struct ChatVisualizationTests {
    private let html = "<div><b>Q1</b> 42</div>"
    private let svg = #"<svg viewBox="0 0 200 80"><text x="6" y="40">Revenue</text></svg>"#

    private func previewBlocks(_ source: String) -> [ChatVisualization] {
        ChatMarkdownBlock.parse(source, renderVisualizations: ChatVisualization.mayContainPreview(source)).compactMap {
            guard case .visualization(let preview) = $0.kind else { return nil }
            return preview
        }
    }

    @Test func staticMarkupAndDiagramsPreserveMarkdownBoundariesAndExactSource() throws {
        let source = """
        ## Result

        A **mixed** answer with a [link](https://example.invalid).

        ```html-preview
        \(html)
        ```

        ~~~visualization
        \(svg)
        ~~~

        ```mermaid
        flowchart LR
          A --> B
        ```

        ```swift
        print("after")
        ```

        Last line.
        """
        let blocks = ChatMarkdownBlock.parse(source, renderVisualizations: true)
        try #require(blocks.count == 7)
        #expect(blocks[0].kind == .heading(2))
        #expect(blocks[1].text.runs.contains { $0.inlinePresentationIntent == .stronglyEmphasized })
        #expect(blocks[1].text.runs.contains { $0.link?.absoluteString == "https://example.invalid" })
        #expect(blocks[5].kind == .code)
        #expect(String(blocks[6].text.characters) == "Last line.")
        let previews = previewBlocks(source)
        #expect(previews.map(\.language) == ["html", "svg", "mermaid"])
        #expect(previews.map(\.source) == [html, svg, "flowchart LR\n  A --> B"])
        let raw = " \r\n<div>🍊 café</div> \t\r\n"
        #expect(previewBlocks("🍎\r\n````html-preview\r\n\(raw)\r\n`````").first?.source == raw)
    }

    @Test func ordinaryCodeNestedExamplesAndIncompletePreviewsStayInert() {
        let block = "```html-preview\n\(html)\n```"
        #expect(ChatMarkdownBlock.parse(block).map(\.kind) == [.code])
        for text in [
            "```html\n\(html)\n```", "```svg\n\(svg)\n```", "```swift\n\(html)\n```",
            "```html-preview disabled\n\(html)\n```", "```html-preview\n\(html)",
            "```html-preview\n\(html)\n~~~", "````html-preview\n\(html)\n```",
            "```html-preview\n\(html)\u{2028}```",
            "```html-preview\n\(html)\n    ```", "```visualization\n<svg><g></g>\n```",
            "```visualization\n<div>unfinished\n```", "```mermaid\n \t\n```",
            "```html-preview\nfile:///tmp/report.html\n```", "```visualization\n\(html)\0\n```",
            "> ```visualization\n> \(svg)\n> ```", "- ```mermaid\n  graph LR\n  ```",
            "````markdown\n\(block)\n````", "    ```visualization\n    \(svg)\n    ```", svg
        ] {
            #expect(previewBlocks(text).isEmpty, "Unexpected preview in \(text)")
            let row = ChatMessage(id: "example", role: .assistant, text: text, status: "completed")
            #expect(row.visualizationBlocks == nil)
        }
    }

    @Test func onlyConfirmedAssistantRowsCanDisplayVisuals() {
        let source = "```html-preview\n\(html)\n```"
        for role: ChatMessage.Role in [.assistant, .user, .handoff, .recovery] {
            for status in [nil, "sent", "streaming", "interrupted", "failed", "unknown", "completed"] {
                let row = ChatMessage(id: "same", role: role, text: source, status: status)
                #expect(row.allowsVisualizations == (role == .assistant && status == "completed"))
            }
        }
    }

    @Test func boundsLeaveExtraBlocksAvailableAsCode() {
        let block = "```html-preview\n\(html)\n```\n"
        let source = String(repeating: block, count: 5)
        #expect(previewBlocks(source).count == 3)
        let blocks = ChatMarkdownBlock.parse(source, renderVisualizations: true)
        #expect(blocks.filter { $0.kind == .code }.count == 2)
        let large = String(repeating: "é", count: 65_536)
        #expect(previewBlocks("```html-preview\n<p>\(large)</p>\n```").isEmpty)
        #expect(!ChatVisualization.mayContainPreview("A regular reply with inline `code`."))
        #expect(!ChatVisualization.mayContainPreview(String(repeating: large, count: 4) + block))
    }

    @Test(arguments: ["codex", "claude", "cursor"])
    func restoredMainAndDelegatedHistoryUseTheSameProjection(provider: String) throws {
        let source = "```visualization\n\(svg)\n```"
        for name in ["main", "worker"] {
            var agent = ChatFixture.agent(name, state: "idle", turn: nil, provider: provider)
            agent.messages = [
                .init(id: "q", role: "user", text: source, status: "completed"),
                .init(id: "a", role: "assistant", text: source, status: "completed")
            ]
            let saved = try JSONEncoder().encode(agent)
            let reloaded = try JSONDecoder().decode(NativeAgent.self, from: saved)
            let rows = ChatTranscript.rows(for: reloaded)
            #expect(rows.map(\.allowsVisualizations) == [false, true])
            #expect(ChatMessageGroup.rows(rows).map(\.copyText) == [source, source])
            let answer = try #require(rows.last)
            #expect(previewBlocks(answer.text).first?.source == svg)
            #expect(String(answer.answerPreview.characters) == "Visualization")
            #expect(String(answer.homeAnswerPreview.characters) == "Visualization")
            #expect(reloaded.messages == agent.messages)
        }
    }

    @Test @MainActor func longTranscriptLeavesDistantVisualsUnmounted() async throws {
        let messages = (0..<500).map { index in
            ChatMessage(id: "m-\(index)", role: .assistant, text: "```html-preview\n<p>\(index)</p>\n```",
                        status: "completed")
        }
        let view = HostedView(ScrollView {
            VStack(spacing: 20) {
                ChatMessageRows(messages: messages, lazyHistorySpacing: 20) { _ in EmptyView() }
            }
        }, width: 520, height: 380)
        defer { view.close() }
        func mounted() -> [String] { view.views(ChatMessageHitArea.Area.self).compactMap(\.messageID) }
        try await view.wait(for: "visible and measured transcript rows") {
            mounted().contains("m-0") && mounted().contains("m-499")
        }
        #expect(!mounted().contains("m-250"))
    }

    @Test @MainActor func completedRowExposesAccessibleSourceWithoutMutatingFullCopy() async throws {
        try await PromptTrackingLoop().run { try await checkCompletedRow() }
    }

    @MainActor private func checkCompletedRow() async throws {
        let source = "Before [report](file:///tmp/report.html)\n\n```html-preview\n\(html)\n```\n\nAfter"
        let previews = FilePreviewNavigation()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func chat(_ status: String) -> some View {
            let row = ChatMessage(id: "answer", role: .assistant, text: source, status: status)
            return ChatMessageRows(messages: [row], pasteboard: board) { _ in EmptyView() }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .chatMessageSurface().environment(previews).environment(\.accessibilityEnabled, true)
                .environment(\.openURL, OpenURLAction { _ in
                    Issue.record("Message controls should never activate a neighboring link")
                    return .discarded
                })
        }
        let view = HostedView(chat("sent"), width: 560, height: 760)
        defer { view.close() }
        func control(_ id: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == id }
        }
        try await view.wait(for: "streaming answer") { control("chat-message-details") != nil }
        #expect(control("inline-visualization-source") == nil)
        view.host.rootView = chat("completed")
        try await view.wait(for: "completed answer controls") { control("inline-visualization-source") != nil }
        try #require(control("inline-visualization-source")).press()
        try await view.wait(for: "underlying source") { view.displayedText(html) != nil }
        #expect(control("inline-visualization-source")?.label == "Show preview")
        #expect(control("chat-message-copy") == nil)
        try #require(control("inline-visualization-copy")).press()
        try await view.wait(for: "original block on private pasteboard") { board.string(forType: .string) == html }
        try await view.wait(for: "expand control") { control("inline-visualization-expand")?.isEnabled == true }
        try #require(control("inline-visualization-expand")).press()
        try await view.wait(for: "in-memory preview") { previews.current?.request.inlineHTML == html }
        #expect(previews.current?.request.inlineSource == html)
        #expect(previews.current?.request.path == nil)
        #expect(control("chat-message-copy") == nil)
        previews.close()
        let row = try #require(view.views(ChatMessageHitArea.Area.self).first { $0.messageID == "answer" })
        let frame = row.convert(row.bounds, to: view.host)
        try view.clickMessage(CGPoint(x: frame.minX + 15, y: frame.minY + 8))
        try await view.wait(for: "message details") { control("chat-message-copy") != nil }
        try #require(control("chat-message-copy")).press()
        try await view.wait(for: "exact full answer") { board.string(forType: .string) == source }
    }
}
