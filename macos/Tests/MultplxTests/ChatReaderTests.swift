import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

@Suite(.serialized) @MainActor
struct ChatReaderTests {
    @MainActor private final class LayoutPass { var finished = false }

    private func afterLayout(_ view: HostedView<NativeChatConversation>) async throws {
        let pass = LayoutPass()
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated { pass.finished = true }
        }
        try await view.wait(for: "pending scroll requests") { pass.finished }
        view.host.layoutSubtreeIfNeeded()
    }

    private func history(_ count: Int) -> NativeAgent {
        var agent = ChatFixture.agent(state: "idle", turn: nil)
        for index in 1...count {
            agent.messages.append(NativeMessage(id: "p\(index)", role: "user", text: "Read part \(index)", status: "sent"))
            agent.messages.append(NativeMessage(id: "r\(index)", role: "assistant", text: "Received part \(index)", status: "completed"))
        }
        return agent
    }

    @Test(arguments: [CGFloat(785), 1_120])
    func followFastRepliesAndStreamingGrowthUnlessReadingHistory(width: CGFloat) async throws {
        var agent = history(5)
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([agent]))
        let drafts = chat.drafts.drafts(for: agent.target)
        func reader() -> NativeChatConversation {
            NativeChatConversation(controller: chat, agent: agent, writable: false)
        }
        let view = HostedView(reader(), width: width, height: 542)
        defer { view.close() }
        let scroll = try #require(view.views(NSScrollView.self).first)
        let clip = scroll.contentView
        let document = try #require(scroll.documentView)
        func area(_ id: String) -> CGRect? {
            guard let row = view.views(ChatMessageHitArea.Area.self).first(where: { $0.messageID == id }) else { return nil }
            return row.convert(row.bounds, to: document)
        }
        func checkTail(_ id: String) async throws {
            try await view.wait(for: "visible end of \(id) at \(width)") {
                guard let rect = area(id), scroll.verticalScroller is AstraScroller else { return false }
                return rect.maxY <= clip.bounds.maxY - 29 && abs(document.frame.height - clip.bounds.maxY) < 1
            }
            let rect = try #require(area(id))
            #expect(rect.maxX <= clip.bounds.maxX && rect.minX >= clip.bounds.minX)
            #expect(rect.minY >= clip.bounds.minY)
        }
        func submit(_ index: Int) throws {
            let item = ChatDelivery(id: "p\(index)", text: "Read part \(index)", attachments: [], timestamp: .now)
            try drafts.stage(item, from: nil, replacing: nil)
        }
        try await checkTail("r5")
        try submit(6)
        try await checkTail("p6")
        // The Stop controls take space from the viewport just before a fast reply.
        view.window.setContentSize(CGSize(width: width, height: 502))
        try await view.wait(for: "smaller viewport") { clip.frame.height <= 494 }
        agent = history(6)
        view.host.rootView = reader()
        try await checkTail("r6")
        let before = document.frame.height
        func stream(_ lines: Int) {
            agent.messages[11] = NativeMessage(id: "r6", role: "assistant",
                                               text: String(repeating: "Next line\n\n", count: lines), status: "streaming")
            view.host.rootView = reader()
        }
        stream(5)
        try await view.wait(for: "growing reply") {
            view.host.layoutSubtreeIfNeeded()
            return document.frame.height > before
        }
        try await checkTail("r6")
        view.window.setContentSize(CGSize(width: 620, height: 450))
        try await view.wait(for: "narrow resize") { clip.frame.width <= 620 && clip.frame.height < 450 }
        try await checkTail("r6")

        clip.scroll(to: .zero)
        scroll.reflectScrolledClipView(clip)
        try await view.wait(for: "history at top") { area("p1").map(clip.bounds.contains) == true }
        let previous = document.frame.height
        stream(9)
        try await view.wait(for: "growth below history") {
            view.host.layoutSubtreeIfNeeded()
            return document.frame.height > previous
        }
        try await afterLayout(view)
        #expect(clip.bounds.minY == 0)
        let first = try #require(area("p1"))
        #expect(clip.bounds.contains(first))
        try submit(7)
        try await checkTail("p7")
        #expect(await peer.writes.isEmpty)
    }

    @Test func explicitDestinationWinsOverFollowing() async throws {
        let agent = history(12)
        let (chat, _) = try await ChatFixture.open(ChatFixture.projection([agent]))
        let visit = ResumePointsVisit(id: "reader", message: "p4")
        let view = HostedView(NativeChatConversation(controller: chat, agent: agent, writable: false, resumeVisit: visit),
                              width: 785, height: 382)
        defer { view.close() }
        let scroll = try #require(view.views(NSScrollView.self).first)
        let document = try #require(scroll.documentView)
        func targetVisible() -> Bool {
            guard let row = view.views(ChatMessageHitArea.Area.self).first(where: { $0.messageID == "p4" }) else { return false }
            let rect = row.convert(row.bounds, to: document)
            return visit.destination == nil && scroll.contentView.bounds.minY > 0
                && scroll.contentView.bounds.contains(rect)
        }
        try await view.wait(for: "resumed fourth prompt", until: targetVisible)
        let before = document.frame.height
        view.host.rootView = NativeChatConversation(controller: chat, agent: history(13), writable: false, resumeVisit: visit)
        try await view.wait(for: "new reply while reading restored history") {
            view.host.layoutSubtreeIfNeeded()
            return document.frame.height > before
        }
        try await afterLayout(view)
        #expect(targetVisible(), "Restored prompt no longer visible in \(scroll.contentView.bounds)")
    }
}
