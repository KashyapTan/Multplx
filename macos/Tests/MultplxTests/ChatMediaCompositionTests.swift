import SwiftUI
import Testing
@testable import Multplx

@Suite(.serialized) @MainActor struct ChatMediaCompositionTests {
    private let diagram = "~~~mermaid\nflowchart LR\n  A --> B\n~~~"

    @Test func deliveredImageKeepsTheSameComposerWidthAndDraftAsPlainText() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bytes = try ChatImageFixture.raster()
        var main = ChatFixture.agent(state: "idle", turn: nil)
        main.messages = [.init(id: "previous:reply", role: "assistant", text: "Ready", status: "completed")]
        let peer = ChatImagePeer(main, bytes)
        let host = NativeHostStore(home: directory.appending(path: "home"), transport: peer)
        let workspace = Workspace(demo: true, host: host)
        workspace.chat.bind(host: host)
        await host.refresh()
        let snapshot = try PortfolioSnapshot(native: ChatFixture.projection([main]), home: host.home)
        let draft = workspace.chat.drafts.drafts(for: main.target).draft
        draft.text = "Keep this draft"
        let dock = OrbitHomeChat(workspace: workspace, snapshot: snapshot, hasDraft: .constant(true),
                                 maximumHeight: 300)
            .environment(workspace).environment(host).environment(workspace.filePreviews)
            .environment(\.accessibilityEnabled, true)
        let view = HostedView(dock, width: 540, height: 400)
        defer { view.close() }
        func editor() -> NSTextView? { view.views(NSTextView.self).first { $0.isEditable } }
        try await view.wait(for: "initial draft") { editor()?.string == draft.text }
        let field = try #require(editor())
        let scroll = try #require(field.enclosingScrollView?.enclosingScrollView)
        func measure(width: CGFloat) async throws -> CGFloat {
            view.window.setContentSize(CGSize(width: width, height: 400))
            try await view.wait(for: "resized Home dock") { abs(view.host.bounds.width - width) < 1 }
            let elements = view.widgetElements()
            func frame(_ id: String) throws -> CGRect {
                let screen = try #require(elements.first { $0.id == id }?.frame)
                return view.host.convert(view.window.convertFromScreen(screen), from: nil)
            }
            let clip = scroll.contentView.convert(scroll.contentView.bounds, to: view.host)
            let composer = try frame("chat-composer-container")
            let send = try frame("chat-composer-send")
            #expect(editor() === field && field.string == "Keep this draft")
            #expect(abs(composer.midX - view.host.bounds.midX) < 1)
            #expect(composer.minX >= clip.minX && composer.maxX <= clip.maxX)
            #expect(clip.contains(send) && send.maxX < composer.maxX)
            return composer.width
        }

        let wide = try await measure(width: 540)
        let narrow = try await measure(width: 396)
        var answer = NativeMessage(id: "exec:reply", role: "assistant", text: diagram, status: "completed")
        answer.images = [ChatImageFixture.image(bytes)]
        main.messages.append(answer)
        await peer.publish(main)
        await host.refresh()
        try await view.wait(for: "inline Home image") {
            view.widgetElements().contains { $0.id == "chat-image-1" && $0.value == "Loaded" }
        }
        #expect(!view.widgetElements().contains { $0.id == "inline-visualization-source" })
        let narrowWithImage = try await measure(width: 396)
        let wideWithImage = try await measure(width: 540)
        #expect(abs(narrowWithImage - narrow) < 1)
        #expect(abs(wideWithImage - wide) < 1)
        #expect(await peer.writes == 0)
    }

    @Test func oneAnswerKeepsItsDiagramAndImageActionsSeparate() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bytes = try ChatImageFixture.raster()
        let image = ChatImageFixture.image(bytes)
        var agent = ChatFixture.agent(state: "idle", turn: nil)
        var tool = NativeMessage(id: "exec:tool:capture", role: "system", text: "Integration tool", status: "completed")
        tool.images = [image]
        var answer = NativeMessage(id: "exec:answer", role: "assistant", text: diagram, status: "completed")
        answer.images = [image]
        agent.messages = [tool, answer]
        let peer = ChatImagePeer(agent, bytes)
        let host = NativeHostStore(home: directory.appending(path: "home"), transport: peer)
        await host.refresh()
        let restored = try #require(host.snapshot?.main)
        let rows = ChatTranscript.rows(for: restored)
        let row = try #require(rows.last)
        #expect(String(row.homeAnswerPreview.characters) == "Diagram")
        #expect(ChatMessageGroup(first: row).copyText == diagram)
        #expect(restored.hasFinalReply(answer.id, in: rows))
        let previews = FilePreviewNavigation()
        let content = ChatMessageRows(messages: rows) { _ in EmptyView() }
            .chatMessageSurface().environment(host).environment(previews).environment(\.accessibilityEnabled, true)
        let view = HostedView(content, width: 600, height: 880)
        defer { view.close() }
        func control(_ id: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == id }
        }
        try await view.wait(for: "independent diagram source and loaded photo") {
            control("inline-visualization-source") != nil && control("chat-image-1")?.value == "Loaded"
        }
        #expect(control("chat-tool-image-1") == nil)
        try #require(control("chat-image-1")).press()
        try await view.wait(for: "gallery without a file link") { previews.expanded != nil }
        #expect(previews.current == nil && control("chat-message-copy") == nil)
        previews.close()
        #expect(!previews.isPresented && control("inline-visualization-source") != nil)
        #expect(await peer.writes == 0)
    }
}
