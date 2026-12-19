import SwiftUI
import Testing
@testable import Multplx

@Suite @MainActor struct OrbitChatTests {
    @Test func failedWorkerPreservesDraftAndHomeReviewOnlyExpandsTheSavedQueue() async throws {
        var main = ChatFixture.agent(state: "failed", turn: nil)
        main.paused = true
        main.queue = [NativeQueueItem(id: "retained", text: "Original request", held: false)]
        let worker = ChatFixture.agent("worker", state: "failed", turn: nil)
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([main, worker]))
        #expect(main.homeReviewLabel == "Failed · Queue paused · 1 message saved · Review queue")
        #expect(!chat.canSend(main) && !chat.canSend(worker))
        #expect(worker.isFailedWorker && !chat.showsComposer(for: worker))
        let drafts = chat.drafts.drafts(for: worker.target)
        drafts.draft.text = "Worker draft"
        #expect(chat.showsComposer(for: worker) && !chat.canSend(worker))
        let home = chat.drafts.drafts(for: main.target)
        var changed = main
        changed.queue = []
        chat.prepareQueueReview(changed)
        #expect(!home.expanded)
        chat.prepareQueueReview(main)
        #expect(home.expanded && home.draft.text.isEmpty)
        #expect(drafts.draft.text == "Worker draft" && !drafts.expanded)
        #expect(chat.main?.queue == main.queue)
        #expect(await peer.writes.isEmpty)
    }

    @Test func homeRetainsTheLastFourMessagesInDeliveryOrder() {
        let text = "  Please review\nKeep it small.\n"
        let rows = [
            ChatMessage(id: "a", role: .assistant, text: "Ready"),
            ChatMessage(id: "b", role: .user, text: text),
            ChatMessage(id: "c", role: .assistant, text: "Reading", timestamp: .distantFuture),
            ChatMessage(id: "d", role: .assistant, text: ""),
            ChatMessage(id: "e", role: .recovery, text: "Check delivery"),
            ChatMessage(id: "f", role: .assistant, text: "Reviewed", timestamp: .distantPast),
            ChatMessage(id: "g", role: .user, text: text, status: "sending")
        ]
        let recent = ChatTranscript.recent(rows)
        #expect(recent.map(\.id) == ["b", "c", "f", "g"])
        #expect(recent.first?.promptPreview == "Please review…")
        #expect(recent.last?.text == text)
        #expect(ChatTranscript.recent([]).isEmpty)
    }

    @Test func floatingDetailsStayAlignedToTheirMessageAndOutOfTheComposer() {
        let bounds = CGRect(x: 5, y: 4, width: 350, height: 280)
        let size = CGSize(width: 200, height: 40)
        let upper = CGRect(x: 230, y: 1, width: 105, height: 22)
        let lower = CGRect(x: 12, y: 218, width: 320, height: 22)
        #expect(ChatTrayLayout(row: upper, compact: false, trailing: true).origin(in: bounds, size: size)
                == CGPoint(x: 140, y: 33))
        #expect(ChatTrayLayout(row: lower, compact: false, trailing: false).origin(in: bounds, size: size)
                == CGPoint(x: 17, y: 176))
        #expect(ChatTrayLayout(row: lower, compact: true, trailing: true).origin(in: bounds, size: size)
                == CGPoint(x: 137, y: -42))
    }

    @Test func finalReplyUsesEmptySpaceBelowTheTranscriptWhenItsTrayFits() {
        let reply = CGRect(x: 24, y: 184, width: 330, height: 40)
        let tray = CGSize(width: 240, height: 38)
        let layout = ChatTrayLayout(row: reply, compact: false, trailing: false, transcriptEnd: reply.maxY)
        let roomy = CGRect(x: 0, y: 0, width: 400, height: 320)
        let tight = CGRect(x: 0, y: 0, width: 400, height: 242)
        #expect(layout.origin(in: roomy, size: tray).y == reply.maxY + 6)
        #expect(layout.origin(in: tight, size: tray).y + tray.height == reply.minY - 6)
    }

    @Test func homeMountsOnlyRecentMainMessagesAndKeepsTheHeldEditInFullChat() async throws {
        var main = ChatFixture.agent()
        let held = NativeQueueItem(id: "held", text: "Editing pending input", held: true)
        main.queue = [held]
        main.messages = (1...6).map {
            NativeMessage(id: "message-\($0)", role: $0.isMultiple(of: 2) ? "assistant" : "user",
                          text: "Message \($0)", status: "completed")
        }
        main.messages.append(.init(id: "long", role: "user",
                                   text: String(repeating: "Compare the two options.\n", count: 14),
                                   status: "completed"))
        let worker = ChatFixture.agent("reviewer")
        let projection = ChatFixture.projection([main, worker])
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let peer = ChatPeer(projection)
        let host = NativeHostStore(home: directory.appending(path: "home"), transport: peer)
        let workspace = Workspace(demo: true, host: host)
        workspace.chat.bind(host: host)
        await host.refresh()
        let snapshot = try PortfolioSnapshot(native: projection, home: host.home)
        let drafts = workspace.chat.drafts.drafts(for: main.target)
        drafts.draft.text = "Ordinary input"
        drafts.beginEditing(held)
        let reviewer = workspace.chat.drafts.drafts(for: worker.target)
        reviewer.draft.text = "Review input"

        let home = HostedView(OrbitHomeChat(workspace: workspace, snapshot: snapshot, hasDraft: .constant(false))
            .environment(workspace).environment(host), width: 430, height: 400)
        defer { home.close() }
        try await home.wait(for: "home transcript") { home.views(ChatMessageHitArea.Area.self).count == 4 }
        try await home.wait(for: "home draft") {
            home.views(NSTextView.self).contains { $0.isEditable && $0.string == "Ordinary input" }
        }
        func lastFrame() throws -> CGRect {
            try #require(home.views(ChatMessageHitArea.Area.self).map {
                $0.convert($0.bounds, to: home.host)
            }.max { $0.maxY < $1.maxY })
        }
        let collapsed = try lastFrame()
        try home.click(CGPoint(x: collapsed.maxX + 15, y: collapsed.minY + 11))
        try await home.wait(for: "long home prompt expanded") {
            home.views(ChatMessageHitArea.Area.self).contains { $0.bounds.height > 70 }
        }
        let expanded = try lastFrame()
        try home.click(CGPoint(x: expanded.maxX + 15, y: expanded.minY + 11))
        try await home.wait(for: "long home prompt collapsed") {
            home.views(ChatMessageHitArea.Area.self).allSatisfy { $0.bounds.height < 30 }
        }
        for (agent, expected) in [(main, held.text), (worker, "Review input")] {
            let full = HostedView(NativeChatConversation(controller: workspace.chat, agent: agent, writable: true),
                                  width: 500, height: 670)
            defer { full.close() }
            try await full.wait(for: "scoped draft") {
                full.views(NSTextView.self).contains { $0.isEditable && $0.string == expected }
            }
        }
        #expect(drafts.draft.text == "Ordinary input")
        #expect(drafts.current.text == held.text)
        #expect(reviewer.current.text == "Review input")
        #expect(await peer.writes.isEmpty)
    }

    @Test func browserHandoffPreservesIndependentDraftsAndNeverSends() async throws {
        let main = ChatFixture.agent()
        let worker = ChatFixture.agent("reviewer")
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([main, worker]))
        let draft = chat.drafts.drafts(for: main.target)
        let other = chat.drafts.drafts(for: worker.target)
        draft.draft.text = "Please check"
        other.draft.text = "Private worker note"
        let link = try #require(URL(string: "https://example.invalid/path"))
        try chat.appendLink(link, to: main.target)
        #expect(draft.draft.text == "Please check\nhttps://example.invalid/path")
        for bad in ["file:///tmp/report", "https://user@example.invalid", "https://example.invalid?t=s",
                    "https://example.invalid#secret"] {
            let url = try #require(URL(string: bad))
            #expect(throws: (any Error).self) { try chat.appendLink(url, to: main.target) }
        }
        let stale = ChatFixture.agent(revision: 1).target
        #expect(throws: (any Error).self) { try chat.appendLink(link, to: stale) }
        #expect(throws: (any Error).self) { try chat.appendLink(link, to: worker.target) }
        draft.draft.deliveryID = "uncertain"
        #expect(throws: (any Error).self) { try chat.appendLink(link, to: main.target) }
        draft.draft.deliveryID = nil
        draft.beginEditing(NativeQueueItem(id: "held", text: "Pending", held: true))
        #expect(throws: (any Error).self) { try chat.appendLink(link, to: main.target) }
        #expect(draft.current.text == "Pending")
        #expect(draft.draft.text == "Please check\nhttps://example.invalid/path")
        #expect(other.current.text == "Private worker note")
        #expect(await peer.writes.isEmpty)
    }

    @Test func disconnectedRecipientCannotAcceptBrowserDraft() async throws {
        let main = ChatFixture.agent()
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([main], readOnly: true))
        let link = try #require(URL(string: "https://example.invalid"))
        #expect(throws: (any Error).self) { try chat.appendLink(link, to: main.target) }
        #expect(chat.drafts.drafts(for: main.target).draft.text.isEmpty)
        #expect(await peer.writes.isEmpty)
    }
}
