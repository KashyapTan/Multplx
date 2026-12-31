import SwiftUI
import Testing
import WebKit
@testable import Multplx

@MainActor @Suite(.serialized) struct InlineVisualizationTests {
    @Test func capsZoomAndPreservesReadableOverflow() {
        let fit = ArtifactHTML.Fit(width: 500, cap: 300)
        #expect(fit.zoom(for: CGSize(width: 450, height: 250)) == 1)
        #expect(fit.zoom(for: CGSize(width: 500, height: 330)) == 300.0 / 330)
        #expect(fit.zoom(for: CGSize(width: 1800, height: 2200)) == 0.8)
    }

    @Test func oversizedHTMLFitsWithinTheViewportWithoutEnablingPageScripts() async throws {
        let colors = ChatPalette(text: 0xEFEFEF, background: 0x223344, scheme: .dark)
        let view = HostedView(InlineVisualization(language: "html",
            source: "<html><body style='background:white'><div style='width:850px;height:900px'>Wide</div></body></html>")
            .environment(\.chatPalette, colors), width: 500, height: 700)
        defer { view.close() }
        try await view.wait(for: "bounded zoom") { view.views(WKWebView.self).first?.pageZoom == 0.8 }
        let web = try #require(view.views(WKWebView.self).first)
        #expect(web.bounds.height <= 390 && web.bounds.width <= 500)
        #expect(!web.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        let markup = try #require((web.navigationDelegate as? ArtifactHTML.Coordinator)?.source)
        #expect(markup.contains("--chat-background:#223344"))
    }

    @Test func staticContentUsesOfflineReaderAndKeepsSourceThroughExpansion() async throws {
        let source = """
        <h2>Quarterly revenue</h2>
        <script>document.body.replaceChildren('Wrong version')</script>
        """
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let previews = FilePreviewNavigation()
        let view = HostedView(InlineVisualization(language: "html", source: source, pasteboard: board)
            .environment(previews).environment(\.accessibilityEnabled, true).frame(maxHeight: .infinity, alignment: .top), width: 460, height: 340)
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
        #expect(!view.views(WKWebView.self).isEmpty)
        let restored = try #require(view.views(WKWebView.self).first)
        let delegate = try #require(restored.navigationDelegate as? ArtifactHTML.Coordinator)
        delegate.webViewWebContentProcessDidTerminate(restored)
        try await view.wait(for: "source on preview failure") { view.displayedText(source) != nil }
    }

    @Test(arguments: ["html", "svg"])
    func returningPreviewsWarmBeforeReentry(language: String) async throws {
        let source = language == "svg" ? "<svg viewBox='0 0 460 260'><text y='24'>Report</text></svg>"
            : "<div style='height:260px'>Report</div>"
        let view = HostedView(ScrollView {
            VStack(spacing: 0) {
                InlineVisualization(language: language, source: source)
                Color.clear.frame(height: 2000)
            }
        }, width: 460, height: 400)
        defer { view.close() }
        func loaded() -> WKWebView? {
            view.views(WKWebView.self).first { !$0.isLoading && $0.estimatedProgress == 1 }
        }
        try await view.wait(for: "visible preview") { loaded() != nil }
        let original = try #require(loaded())
        let scroll = try #require(view.views(NSScrollView.self).first)
        func move(_ y: CGFloat) {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            view.host.layoutSubtreeIfNeeded()
        }
        move(570)
        try await Task.sleep(for: .milliseconds(100))
        #expect(loaded() === original)
        move(1600)
        try await view.wait(for: "release distant preview") { view.views(WKWebView.self).isEmpty }
        move(570)
        try await view.wait(for: "preload before re-entry") { loaded() != nil }
        let returning = try #require(loaded())
        move(0)
        try await Task.sleep(for: .milliseconds(100))
        #expect(loaded() === returning)
    }

    @Test func onlyVisibleVisualsMountAndOverflowIsInteractive() async throws {
        let view = HostedView(ScrollView {
            // Eager rows exercise the measured transcript tail.
            VStack(spacing: 0) {
                ForEach(0..<6) { index in
                    InlineVisualization(language: "html", source: "<p>Visual \(index)</p><div style=\"height:800px;width:900px\"></div>")
                }
            }
        }, width: 460, height: 160)
        defer { view.close() }
        func loaded(_ index: Int) -> Bool {
            let rendered = view.views(WKWebView.self)
            guard rendered.count == 1,
                  let delegate = rendered[0].navigationDelegate as? ArtifactHTML.Coordinator else { return false }
            return delegate.source?.hasPrefix("<!doctype html><p>Visual \(index)</p>") == true
        }
        try await view.wait(for: "first visual only") { loaded(0) }
        let first = try #require(view.views(WKWebView.self).first)
        #expect(first.bounds.width <= 460 && first.bounds.height <= 220)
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
            .environment(previews).environment(\.accessibilityEnabled, true).frame(maxHeight: .infinity, alignment: .top), width: 280, height: 350)
        defer { view.close() }
        try await view.wait(for: "fitted diagram") {
            guard let web = view.views(WKWebView.self).first else { return false }
            return web.estimatedProgress == 1 && !web.isLoading
        }
        let web = try #require(view.views(WKWebView.self).first)
        #expect(web.bounds.height <= 145)
        #expect(web.bounds.width <= 280)
        let markup = try #require((web.navigationDelegate as? ArtifactHTML.Coordinator)?.source)
        #expect(markup.contains("background:var(--chat-background)") && markup.contains("overflow:auto"))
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
            .environment(previews).environment(\.accessibilityEnabled, true).frame(maxHeight: .infinity, alignment: .top), width: 540, height: 340)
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

    @Test func readingModeSurvivesABurstOfReplies() async throws {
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
            }.chatMessageSurface().environment(\.accessibilityEnabled, true)
        }
        let view = HostedView(transcript(replies: 0), width: 540, height: 740)
        defer { view.close() }
        func card() -> CGRect? {
            view.views(ChatMessageHitArea.Area.self).first { $0.action == nil }
                .map { $0.convert($0.bounds, to: view.host) }
        }
        try await view.wait(for: "initial preview") { !view.views(WKWebView.self).isEmpty }
        let frame = try #require(card())
        try view.click(CGPoint(x: frame.maxX - 50, y: frame.minY + 18))
        func selectedMode() -> Bool {
            guard card() != nil, view.views(WKWebView.self).isEmpty else { return false }
            return view.displayedText(source) != nil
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
