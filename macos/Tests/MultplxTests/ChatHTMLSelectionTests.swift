import SwiftUI
import Testing
import WebKit
@testable import Multplx

@MainActor @Suite(.serialized)
struct ChatHTMLSelectionTests {
    @Test func expandedAssistantHTMLUsesOnlyTheVisibleSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = AgentFixture.snapshot()
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: ChatPeer(state))
        let workspace = Workspace(demo: false, host: host)
        await host.refresh()
        try #require(workspace.showAgent(state.agents[2].target))
        let previews = workspace.filePreviews
        let html = "<p>Before. <b>Café 🎨</b> orchard. After.</p><p hidden>Private</p>"
        var quotes = [String]()
        let content = InlineVisualization(language: "html", source: html)
            .environment(\.askInSideChat, { quotes.append($0) })
            .frame(maxHeight: .infinity, alignment: .top)
            .filePreviewLayer(previews, store: workspace.store, host: host, scale: 1)
            .environment(workspace)
            .environment(\.accessibilityEnabled, true)
        let view = HostedView(content, width: 560, height: 430)
        defer { view.close() }
        view.window.simulatesKeyWindow = true
        try await view.wait(for: "inline document") { !view.views(WKWebView.self).isEmpty }
        try await view.pressWidget("Expand preview")
        try await view.wait(for: "expanded document") {
            previews.isPresented && view.views(WKWebView.self).contains { !$0.isLoading && $0.estimatedProgress == 1 }
        }
        let web = try #require(view.views(WKWebView.self).first)
        #expect(!web.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        try #require(view.window.makeFirstResponder(web))
        let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
            timestamp: 1, windowNumber: view.window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        func menu() -> NSMenu {
            let menu = NSMenu()
            menu.addItem(withTitle: "Untrusted action", action: nil, keyEquivalent: "")
            web.willOpenMenu(menu, with: event)
            return menu
        }
        #expect(menu().items.isEmpty)
        let match = try await web.find("Café 🎨 orchard")
        try #require(match.matchFound)
        try await view.wait(for: "scoped selection menu") { !menu().items.isEmpty }
        let actions = menu()
        #expect(actions.items.map(\.title) == ["Ask in Side Chat"])
        #expect(quotes.isEmpty)
        actions.performActionForItem(at: 0)
        try await view.wait(for: "exact plain selection") { quotes == ["Café 🎨 orchard"] }
        #expect(!previews.isPresented)
    }
}
