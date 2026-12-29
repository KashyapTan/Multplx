import ScrollChrome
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
        main.requestedModel = "test-model"
        main.preferences = NativePreferences(model: "test-model", permission: "read_only", permissions: ["read_only"],
                                             editable: true, revision: 2, providers: ["codex"])
        main.messages = [.init(id: "previous:reply", role: "assistant", text: "Ready", status: "completed")]
        let peer = ChatImagePeer(main, bytes)
        let host = NativeHostStore(home: directory.appending(path: "home"), transport: peer)
        let suite = "ImageDock.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        await host.refresh()
        let snapshot = try PortfolioSnapshot(native: ChatFixture.projection([main]), home: host.home)
        let draft = workspace.chat.drafts.drafts(for: main.target).draft
        draft.text = "Keep this draft"
        let dock = OrbitHomeChat(workspace: workspace, snapshot: snapshot, hasDraft: .constant(true),
                                 maximumHeight: 300)
            .environment(workspace).environment(host).environment(workspace.filePreviews)
            .environment(\.accessibilityEnabled, true)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, 16)
        let view = HostedView(dock, width: 540, height: 400)
        defer { view.close() }
        func editor() -> NSTextView? { view.views(NSTextView.self).first { $0.isEditable } }
        try await view.wait(for: "initial draft") { editor()?.string == draft.text }
        let field = try #require(editor())
        let scroll = try #require(field.enclosingScrollView?.enclosingScrollView)
        try #require(view.window.makeFirstResponder(field))
        func measure(_ stage: String, width: CGFloat) async throws -> CGFloat {
            view.window.setContentSize(CGSize(width: width, height: 400))
            // The scroll bridge installs its gutter on a later run loop pass.
            // SwiftUI may flatten the controls inside the nested scroll areas.
            let ids = ["chat-composer-container", "chat-composer-attach", "chat-composer-send"]
            var elements = [HostedWidgetElement]()
            try await view.wait(for: "\(stage) at \(width) with \(ids)") {
                view.host.layoutSubtreeIfNeeded()
                guard abs(view.host.bounds.width - width) < 1, scroll.verticalScroller is AstraScroller else {
                    return false
                }
                elements = view.widgetElements(scanVisibleContent: true)
                return ids.allSatisfy { id in
                    elements.contains { $0.id == id && $0.frame?.isEmpty == false }
                }
            }
            func frame(_ id: String) throws -> CGRect {
                let screen = try #require(elements.first { $0.id == id && $0.frame?.isEmpty == false }?.frame)
                return view.host.convert(view.window.convertFromScreen(screen), from: nil)
            }
            #expect(elements.first { $0.id == "chat-composer-send" }?.isEnabled == true)
            let clip = scroll.contentView.convert(scroll.contentView.bounds, to: view.host)
            let composer = try frame("chat-composer-container")
            let add = try frame("chat-composer-attach")
            let send = try frame("chat-composer-send")
            let leading = add.minX - composer.minX
            let trailing = composer.maxX - send.maxX
            #expect(view.window.firstResponder === field)
            #expect(abs(leading - trailing) < 1 && trailing > 0)
            #expect(clip.contains(add))
            if width == 540 { #expect(abs(composer.width - ComposerMetrics.homeWidth) < 1) }
            #expect(editor() === field && field.string == "Keep this draft")
            #expect(abs(composer.midX - view.host.bounds.midX) < 1)
            #expect(composer.minX >= clip.minX && composer.maxX <= clip.maxX)
            #expect(clip.contains(send) && send.maxX < composer.maxX)
            return composer.width
        }

        let wide = try await measure("plain-wide", width: 540)
        let narrow = try await measure("plain-narrow", width: 396)
        var answer = NativeMessage(id: "exec:reply", role: "assistant", text: diagram, status: "completed")
        answer.images = [ChatImageFixture.image(bytes)]
        main.messages.append(answer)
        await peer.publish(main)
        await host.refresh()
        try await view.wait(for: "inline Home image") {
            view.widgetElements(scanVisibleContent: true).contains { $0.id == "chat-image-1" && $0.value == "Loaded" }
        }
        #expect(!view.widgetElements().contains { $0.id == "inline-visualization-source" })
        let narrowWithImage = try await measure("image-narrow", width: 396)
        let wideWithImage = try await measure("image-wide", width: 540)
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

extension ChatMediaCompositionTests {
    @Test func archivedAndCurrentTasksWithTheSameDisplayNameKeepTheirOwnSavedImages() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bytes = try ChatImageFixture.raster()
        let saved = ChatImageFixture.image(bytes, saved: true)
        let current = ChatFixture.agent("current", state: "idle", turn: nil).target
        let archived = ChatFixture.agent("archived", state: "completed", turn: nil).target
        func agent(_ target: NativeTarget) -> NativeAgent {
            var agent = NativeAgent(target: target, name: "Reviewer", role: "reviewer",
                                    provider: "codex", state: target == archived ? "completed" : "idle")
            agent.archived = target == archived
            // The original sender can be outside the bounded transcript.
            // Reuse an ID here to prove the projection scopes even a collision.
            agent.savedImages = [saved, saved]
            return agent
        }
        let snapshot = ChatFixture.projection([ChatFixture.agent(), agent(archived), agent(current)])
        let peer = ChatPeer(snapshot)
        let host = NativeHostStore(home: directory, transport: peer)
        await host.refresh()
        let restored = try #require(host.snapshot)
        let portfolio = try PortfolioSnapshot(native: restored, home: directory)
        let files = ArtifactsWidgetRow.images(portfolio)
        #expect(Set(files.map(\.id)).count == 2)
        #expect(Set(files.compactMap { $0.chatImage?.target }) == Set([archived, current]))
        for target in [archived, current] {
            let task = try #require(portfolio.tasks.first { $0.key == PortfolioTask.key(for: target) })
            let image = try #require(task.artifacts.first?.chatImage)
            #expect(task.artifacts.count == 1 && image.target == target)
            #expect(host.currentChatImage(image) == image)
            #expect(!host.canSaveChatImage(image))
        }
        let stale = ChatFixture.agent("current", state: "idle", revision: 1, turn: nil)
        let old = ChatImageItem(target: stale.target, image: saved)
        #expect(host.currentChatImage(old) == nil)
        await #expect(throws: NativeHostError.self) { try await host.chatImageOriginal(old) }
        #expect(await peer.writes.isEmpty)
    }
}
