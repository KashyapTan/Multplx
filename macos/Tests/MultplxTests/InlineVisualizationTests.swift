import SwiftUI
import Testing
import WebKit
@testable import Multplx

@MainActor @Suite(.serialized) struct InlineVisualizationTests {
    @Test func staticContentUsesOfflineReaderAndKeepsSourceThroughExpansion() async throws {
        let source = """
        <h2>Quarterly revenue</h2>
        <script>document.body.replaceChildren('Wrong version')</script>
        """
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let previews = FilePreviewNavigation()
        let view = HostedView(InlineVisualization(language: "html", source: source, pasteboard: board)
            .environment(previews).frame(maxHeight: .infinity, alignment: .top), width: 460, height: 340)
        defer { view.close() }
        try await view.wait(for: "static preview") {
            guard let web = view.views(WKWebView.self).first else { return false }
            return !web.isLoading && web.estimatedProgress == 1
        }
        let web = try #require(view.views(WKWebView.self).first)
        #expect(!web.configuration.websiteDataStore.isPersistent)
        #expect(!web.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        let heading = try await web.find("Quarterly revenue")
        #expect(heading.matchFound)
        let edge = view.host.bounds.maxX
        try view.click(CGPoint(x: edge - 80, y: 18))
        try await view.wait(for: "original HTML") { view.displayedText(source) != nil }
        #expect(view.views(WKWebView.self).isEmpty)
        try view.click(CGPoint(x: edge - 50, y: 18))
        try await view.wait(for: "verbatim copy") { board.string(forType: .string) == source }
        try view.click(CGPoint(x: edge - 20, y: 18))
        try await view.wait(for: "full-window request") { previews.current != nil }
        let request = try #require(previews.current?.request)
        #expect(request.inlineHTML == source)
        #expect(request.inlineSource == source)
        #expect(request.path == nil)
        #expect(request.baseDirectory == nil)
        previews.close()
        try view.click(CGPoint(x: edge - 80, y: 18))
        try await view.wait(for: "restore preview") { !view.views(WKWebView.self).isEmpty }
        try view.click(CGPoint(x: 18, y: 18))
        try await view.wait(for: "collapse") { view.views(WKWebView.self).isEmpty }
        #expect(view.displayedText(source) == nil)
        try view.click(CGPoint(x: 18, y: 18))
        try await view.wait(for: "reopen") { !view.views(WKWebView.self).isEmpty }
        let restored = try #require(view.views(WKWebView.self).first)
        let delegate = try #require(restored.navigationDelegate as? ArtifactHTML.Coordinator)
        delegate.webViewWebContentProcessDidTerminate(restored)
        try await view.wait(for: "source on preview failure") { view.displayedText(source) != nil }
    }

    @Test func onlyVisibleVisualsMountAndScrollingBelongsToChat() async throws {
        let view = HostedView(ScrollView {
            // Eager rows exercise the measured transcript tail.
            VStack(spacing: 0) {
                ForEach(0..<6) { index in
                    InlineVisualization(language: "html", source: "<p>Visual \(index)</p>")
                }
            }
        }, width: 460, height: 220)
        defer { view.close() }
        func loaded(_ index: Int) -> Bool {
            let rendered = view.views(WKWebView.self)
            guard rendered.count == 1,
                  let delegate = rendered[0].navigationDelegate as? ArtifactHTML.Coordinator else { return false }
            return delegate.source == "<p>Visual \(index)</p>"
        }
        try await view.wait(for: "first visual only") { loaded(0) }
        let first = try #require(view.views(WKWebView.self).first)
        let target = try #require(view.host.hitTest(CGPoint(x: 180, y: 110)))
        #expect(!target.isDescendant(of: first))
        let scroll = try #require(view.views(NSScrollView.self).first)
        let document = try #require(scroll.documentView)
        _ = document.scrollToVisible(CGRect(x: 0, y: document.bounds.maxY - 2, width: 2, height: 2))
        try await view.wait(for: "last visual only") { loaded(5) }
        #expect(first.window == nil)
    }

    @Test(arguments: [#"viewBox="0 0 930 190""#, "width='930px' height='190'"])
    func wideDiagramFitsNarrowChatAndPreservesExactSVG(attributes: String) async throws {
        let source = """
        <svg \(attributes)><text y="42" x="22">Preparing review</text></svg>
        """
        let previews = FilePreviewNavigation()
        let view = HostedView(InlineVisualization(language: "svg", source: source)
            .environment(previews).frame(maxHeight: .infinity, alignment: .top), width: 280, height: 350)
        defer { view.close() }
        try await view.wait(for: "fitted diagram") {
            guard let web = view.views(WKWebView.self).first else { return false }
            return web.estimatedProgress == 1 && !web.isLoading
        }
        let web = try #require(view.views(WKWebView.self).first)
        #expect(web.bounds.height <= 145)
        #expect(web.bounds.width <= 280)
        let text = try await web.find("Preparing review")
        #expect(text.matchFound)
        try view.click(CGPoint(x: 260, y: 18))
        try await view.wait(for: "expanded diagram") { previews.current != nil }
        let request = try #require(previews.current?.request)
        #expect(request.inlineSource == source)
        #expect(request.inlineHTML?.contains(source) == true)
        #expect(request.path == nil)
        previews.close()
    }

    @Test func mermaidExpandsAsADrawingAndCopiesTheOriginalDiagram() async throws {
        let source = "flowchart LR\n A[Commit] --> B[Build]\n B --> C[Deploy]"
        let previews = FilePreviewNavigation()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let view = HostedView(InlineVisualization(language: "mermaid", source: source, pasteboard: board)
            .environment(previews).frame(maxHeight: .infinity, alignment: .top), width: 540, height: 340)
        defer { view.close() }
        try await view.wait(for: "rendered diagram") {
            guard let web = view.views(WKWebView.self).first else { return false }
            return !web.isLoading && web.estimatedProgress == 1
        }
        let web = try #require(view.views(WKWebView.self).first)
        let node = try await web.find("Deploy")
        #expect(node.matchFound)
        try view.click(CGPoint(x: 490, y: 18))
        try await view.wait(for: "original Mermaid on pasteboard") { board.string(forType: .string) == source }
        try view.click(CGPoint(x: 520, y: 18))
        try await view.wait(for: "diagram in reader") { previews.current != nil }
        let request = try #require(previews.current?.request)
        #expect(request.inlineSource == source)
        #expect(request.inlineHTML?.contains("<svg") == true)
        #expect(request.inlineHTML?.contains("flowchart LR") == false)
        previews.close()
    }

    @Test(arguments: [true, false])
    func readingModeSurvivesABurstOfReplies(collapsed: Bool) async throws {
        let source = "<h2>Deployment timeline</h2>"
        let visual = ChatMessage(id: "visual", role: .assistant,
                                 text: "~~~html-preview\n\(source)\n~~~", status: "completed")
        func transcript(replies: Int) -> some View {
            let updates = (0..<replies).map {
                ChatMessage(id: "reply-\($0)", role: .assistant, text: "Update \($0)", status: "completed")
            }
            return ScrollView {
                VStack(spacing: 12) {
                    ChatMessageRows(messages: [visual] + updates, lazyHistorySpacing: 12) { _ in EmptyView() }
                }
            }.chatMessageSurface()
        }
        let view = HostedView(transcript(replies: 0), width: 540, height: 740)
        defer { view.close() }
        func card() -> CGRect? {
            view.views(ChatMessageHitArea.Area.self).first { $0.action == nil }
                .map { $0.convert($0.bounds, to: view.host) }
        }
        try await view.wait(for: "initial preview") { !view.views(WKWebView.self).isEmpty }
        let frame = try #require(card())
        try view.click(CGPoint(x: collapsed ? frame.minX + 18 : frame.maxX - 50, y: frame.minY + 18))
        func selectedMode() -> Bool {
            guard let bounds = card(), view.views(WKWebView.self).isEmpty else { return false }
            return collapsed ? bounds.height < 50 : view.displayedText(source) != nil
        }
        try await view.wait(for: "chosen reading mode", until: selectedMode)
        // Ten replies move the original past the six measured transcript rows.
        view.host.rootView = transcript(replies: 10)
        try await view.wait(for: "new replies") {
            view.views(ChatMessageHitArea.Area.self).contains { $0.messageID == "reply-9" }
        }
        #expect(selectedMode())
    }

    @Test func unsupportedDiagramFallsBackToExactSource() async throws {
        let source = "unknown-graph\n  A = B"
        let view = HostedView(InlineVisualization(language: "mermaid", source: source), width: 390, height: 310)
        defer { view.close() }
        try await view.wait(for: "unsupported diagram source") { view.displayedText(source) != nil }
        #expect(view.views(WKWebView.self).isEmpty)
    }
}
