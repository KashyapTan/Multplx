import SwiftUI
import Testing
import WebKit
@testable import Multplx

@MainActor
extension NativeSessionTests {
    @Test func readerLayoutKeepsZoomInsideTheWorkspace() {
        for viewport in [CGSize(width: 850, height: 540), CGSize(width: 1240, height: 800),
                         CGSize(width: 2048, height: 1280)] {
            for zoom in [CGFloat(0.8), 1, 1.3] {
                let layout = ReaderLayout(viewport: viewport, scale: zoom)
                #expect((0.70...0.90).contains(layout.size.width / viewport.width))
                #expect((0.70...0.90).contains(layout.size.height / viewport.height))
                #expect(layout.size.width / layout.scale >= 620)
                #expect(layout.size.height / layout.scale >= 420)
                if viewport.width >= 1240 { #expect(layout.scale == zoom) }
            }
        }
    }

    @Test func readerWrapsAndScrollsLongTaskQuestions() async throws {
        let original = try #require(PortfolioSnapshot.preview.attention.first { $0.kind == .question })
        let question = PortfolioAttention(id: original.id, taskKey: original.taskKey, title: original.title,
            text: String(repeating: original.text + "\n\n", count: 80), kind: .question,
            decision: original.decision, url: nil)
        for (width, height, zoom) in [(850.0, 540.0, 1.3), (1430, 890, 1)] {
            let layout = ReaderLayout(viewport: CGSize(width: width, height: height), scale: zoom)
            let view = HostedView(ReplySheet(item: question) { _, _ in Issue.record("Unexpected reply") }
                .environment(\.readerLayout, layout), width: layout.size.width, height: layout.size.height)
            defer { view.close() }
            try await view.wait(for: "long question") { !view.views(NSScrollView.self).isEmpty }
            let scroll = try #require(view.views(NSScrollView.self).first)
            let document = try #require(scroll.documentView)
            #expect(scroll.bounds.height > 120)
            #expect(document.bounds.width <= scroll.bounds.width + 1)
            #expect(document.bounds.height > scroll.bounds.height)
            _ = document.scrollToVisible(CGRect(x: 0, y: document.bounds.maxY - 8, width: 8, height: 8))
            #expect(scroll.documentVisibleRect.minY > 0)
            let answer = try #require(view.views(NSTextField.self).first { $0.isEditable })
            let editFrame = answer.convert(answer.bounds, to: view.host)
            #expect(view.host.bounds.contains(editFrame))
            #expect(editFrame.maxY < view.host.bounds.maxY - 40)
        }
    }

    @Test func readerUpdatesRetainedHTMLOnlyWhenItsContentChanges() async throws {
        let first = "<h1>First version</h1>"
        let next = "<h1>Second version</h1>"
        let view = HostedView(ArtifactHTML(source: first) { Issue.record("Load failed") })
        defer { view.close() }
        try await view.wait(for: "initial document") { !view.views(WKWebView.self).isEmpty }
        let web = try #require(view.views(WKWebView.self).first)
        let delegate = try #require(web.navigationDelegate as? ArtifactHTML.Coordinator)
        let original = try #require(delegate.navigation)
        view.window.setContentSize(CGSize(width: 840, height: 620))
        view.host.rootView = ArtifactHTML(source: first) { Issue.record("Load failed") }
        view.host.layoutSubtreeIfNeeded()
        #expect(delegate.navigation === original)

        view.host.rootView = ArtifactHTML(source: next) { Issue.record("Replacement failed") }
        try await view.wait(for: "new document in existing view") {
            delegate.source == next && delegate.navigation !== original && !web.isLoading
        }
        #expect(view.views(WKWebView.self).first === web)
    }

    @Test func readerShowsStaticHTMLAndPreservesSource() async throws {
        let fixture = try ChatProviderFixture()
        let server = Process()
        server.executableURL = fixture.executable
        server.arguments = ["serve-composer-viz"]
        server.environment = fixture.environment
        try server.run()
        defer { if server.isRunning { server.terminate() } }
        let address = fixture.root.appendingPathComponent("composer-viz-url")
        try #require(await chatEventually { FileManager.default.fileExists(atPath: address.path) })
        let url = try #require(URL(string: String(contentsOf: address, encoding: .utf8)))
        let resource = url.appendingPathComponent("test-fixture/reader-resource")
        let source = """
        <!doctype html><style>body { background: #30b060; }</style>
        <h1>Checkout &amp; inventory</h1>
        <img src="\(resource)"><link rel="stylesheet" href="\(resource)">
        <script>document.body.style.background = 'red'</script>
        """
        try source.write(to: fixture.root.appendingPathComponent("reader.html"), atomically: true, encoding: .utf8)
        let store = PortfolioStore(client: PortfolioClient(endpoint: url))
        await store.refresh()
        let file = try #require(store.snapshot?.artifacts.first)
        let view = HostedView(ArtifactReader(artifact: file, store: store))
        defer { view.close() }
        try await view.wait(for: "loaded static HTML") {
            guard let web = view.views(WKWebView.self).first else { return false }
            return !web.isLoading && web.estimatedProgress == 1
        }
        let web = try #require(view.views(WKWebView.self).first)
        #expect(!web.configuration.websiteDataStore.isPersistent)
        #expect(!web.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        let heading = try await web.find("Checkout")
        #expect(heading.matchFound)
        let snapshot = try await web.takeSnapshot(configuration: nil)
        let image = try #require(snapshot.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: image))
        let pixel = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        #expect(pixel.greenComponent > pixel.redComponent + 0.2)
        #expect(fixture.calls("unexpected-reader-request").isEmpty)
        try view.click(CGPoint(x: view.host.bounds.maxX - 115, y: 38))
        try await view.wait(for: "verbatim HTML") {
            view.views(NSTextField.self).contains { $0.stringValue == source }
        }
        #expect(view.views(WKWebView.self).isEmpty)
        try view.click(CGPoint(x: view.host.bounds.maxX - 115, y: 38))
        try await view.wait(for: "restored HTML") { !view.views(WKWebView.self).isEmpty }
        let restored = try #require(view.views(WKWebView.self).first)
        let delegate = try #require(restored.navigationDelegate as? ArtifactHTML.Coordinator)
        delegate.webViewWebContentProcessDidTerminate(restored)
        try await view.wait(for: "source after unavailable preview") {
            view.views(NSTextField.self).contains { $0.stringValue == source }
        }
    }
}
