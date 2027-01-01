import ScrollChrome
import SwiftUI
import Testing
import WebKit
@testable import Multplx

private extension ChatPeer {
    func publishReaderSnapshot(_ agent: NativeAgent) {
        var next = NativeHostSnapshot(ownerID: snapshot.ownerID, homeID: snapshot.homeID, cursor: snapshot.cursor + 1,
                                      service: snapshot.service, readOnly: snapshot.readOnly, observedAtMs: snapshot.observedAtMs)
        next.providers = snapshot.providers
        next.agents = [agent]
        snapshot = next
    }
}

@Suite(.serialized) @MainActor
struct ChatReaderTests {
    @MainActor private final class LayoutPass { var finished = false }

    // Keep the same native reader mounted as the controller publishes each reply.
    private struct Reader: View {
        @ObservedObject var controller: ChatController
        var visit: ResumePointsVisit?

        var body: some View {
            NativeChatConversation(controller: controller, agent: controller.main, writable: false, resumeVisit: visit)
                .id(visit?.id)
        }
    }

    private func afterLayout<Content: View>(_ view: HostedView<Content>) async throws {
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
        func publish() async throws {
            await peer.publishReaderSnapshot(agent)
            await chat.refresh()
            try #require(chat.main == agent)
        }
        let view = HostedView(Reader(controller: chat), width: width, height: 542)
        defer { view.close() }
        var scroll = try #require(view.views(NSScrollView.self).first)
        var clip = scroll.contentView
        var document = try #require(scroll.documentView)
        func area(_ id: String) -> CGRect? {
            guard let row = view.views(ChatMessageHitArea.Area.self).first(where: {
                $0.messageID == id && $0.enclosingScrollView === scroll && $0.window === view.window
            }) else { return nil }
            return row.convert(row.bounds, to: document)
        }
        func checkTail(_ id: String, after step: String) async throws {
            do {
                try await view.wait(for: "visible end of \(id) at \(width) after \(step)") {
                    guard let rect = area(id), scroll.verticalScroller is AstraScroller else { return false }
                    return rect.maxY <= clip.bounds.maxY - 29 && abs(document.frame.height - clip.bounds.maxY) < 1
                }
            } catch {
                print("Reader after \(step): row=\(String(describing: area(id))) clip=\(clip.bounds)",
                      "document=\(document.frame) astra=\(scroll.verticalScroller is AstraScroller)")
                throw error
            }
            let rect = try #require(area(id))
            #expect(rect.maxX <= clip.bounds.maxX && rect.minX >= clip.bounds.minX)
            #expect(rect.minY >= clip.bounds.minY)
        }
        func submit(_ index: Int) throws {
            let item = ChatDelivery(id: "p\(index)", text: "Read part \(index)", attachments: [], timestamp: .now)
            try drafts.stage(item, from: nil, replacing: nil)
        }
        try await checkTail("r5", after: "opening")
        try submit(6)
        try await checkTail("p6", after: "submission")
        // The Stop controls take space from the viewport just before a fast reply.
        let initialHeight = clip.frame.height
        view.window.setContentSize(CGSize(width: width, height: 502))
        try await view.wait(for: "smaller viewport") {
            view.host.layoutSubtreeIfNeeded()
            return clip.frame.height < initialHeight && clip.frame.height <= 494
        }
        agent = history(6)
        try await publish()
        try await checkTail("r6", after: "fast reply")
        let before = document.frame.height
        func stream(_ lines: Int) async throws {
            agent.messages[11] = NativeMessage(id: "r6", role: "assistant",
                                               text: String(repeating: "Next line\n\n", count: lines), status: "streaming")
            try await publish()
        }
        try await stream(5)
        try await view.wait(for: "growing reply") {
            view.host.layoutSubtreeIfNeeded()
            return document.frame.height > before
        }
        try await checkTail("r6", after: "streaming growth")
        view.window.setContentSize(CGSize(width: 620, height: 450))
        try await view.wait(for: "narrow resize") {
            view.host.layoutSubtreeIfNeeded()
            return clip.frame.width <= 620 && clip.frame.height < 450
        }
        try await checkTail("r6", after: "narrow resize")
        try await afterLayout(view)
        // Use the scroll view currently displaying the reply after the resize.
        let tail = view.views(ChatMessageHitArea.Area.self).first {
            $0.messageID == "r6" && $0.window === view.window && !$0.visibleRect.isEmpty
        }
        scroll = try #require(tail?.enclosingScrollView)
        clip = scroll.contentView
        document = try #require(scroll.documentView)
        // Drain any correction already queued by the resize before reopening history.
        view.window.layoutIfNeeded()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        try await checkTail("r6", after: "resize settled")

        // Reopen the first prompt through the same resume path as the agent
        // workspace. This inactive window has no foreground wheel gesture.
        let visit = ResumePointsVisit(id: "history", message: "p1")
        view.host.rootView = Reader(controller: chat, visit: visit)
        try await view.wait(for: "first prompt restored after resize") {
            guard let row = view.views(ChatMessageHitArea.Area.self).first(where: {
                $0.messageID == "p1" && $0.window === view.window && !$0.visibleRect.isEmpty
            }), let reader = row.enclosingScrollView, let content = reader.documentView else { return false }
            return visit.destination == nil && reader.contentView.bounds.contains(row.convert(row.bounds, to: content))
        }
        try await afterLayout(view)
        let prompt = view.views(ChatMessageHitArea.Area.self).first {
            $0.messageID == "p1" && $0.window === view.window && !$0.visibleRect.isEmpty
        }
        scroll = try #require(prompt?.enclosingScrollView)
        clip = scroll.contentView
        document = try #require(scroll.documentView)
        let origin = clip.bounds.minY
        let top = try #require(area("p1"))
        try #require(clip.bounds.contains(top))
        try #require(clip.bounds.maxY < document.frame.height)
        let previous = document.frame.height
        try await stream(9)
        try await view.wait(for: "growth below history") {
            view.host.layoutSubtreeIfNeeded()
            return document.frame.height > previous
        }
        try await afterLayout(view)
        #expect(clip.bounds.minY == origin)
        let first = try #require(area("p1"))
        #expect(clip.bounds.contains(first))
        #expect(first.minY == top.minY)
        try submit(7)
        try await checkTail("p7", after: "submission from history")
        #expect(await peer.writes.isEmpty)
    }

    @Test(arguments: ResizeMove.allCases)
    func nativeResizeFinishesOnlyWhileFollowing(move: ResizeMove) async throws {
        let view = HostedView(Color.clear, width: 480, height: 320)
        defer { view.close() }
        let scroll = NSScrollView(frame: view.host.bounds)
        view.host.addSubview(scroll)
        let document = ReaderDocument(frame: scroll.bounds)
        document.setFrameSize(CGSize(width: scroll.bounds.width, height: scroll.bounds.height * 2))
        scroll.documentView = document
        let end = NSView()
        document.addSubview(end)
        let position = ChatReaderPosition()
        position.end = end
        let clip = scroll.contentView
        let origin = document.frame.height - clip.bounds.height
        clip.scroll(to: CGPoint(x: 0, y: origin))
        func layout(atEnd: Bool) -> ChatReaderLayout {
            // Simulate fractional SwiftUI line heights in a pixel-aligned clip.
            let height = document.frame.height + (move == .rounded ? 0.25 : 0)
            return ChatReaderLayout(document: height, viewport: clip.bounds.size, atEnd: atEnd)
        }
        #expect(!position.shouldFollow(layout(atEnd: true)))
        let shrink = clip.bounds.height / 4
        func resize(_ delta: CGFloat) {
            scroll.setFrameSize(CGSize(width: scroll.frame.width, height: scroll.frame.height + delta))
            scroll.tile()
        }
        if move == .reflow || move == .reflowHistory {
            // SwiftUI has the new viewport while the native clip still has
            // the old height. Reflow temporarily shortens the document.
            let original = document.frame.size
            document.setFrameSize(CGSize(width: original.width, height: original.height - 4))
            let smaller = CGSize(width: clip.bounds.width, height: clip.bounds.height - shrink)
            let interim = ChatReaderLayout(document: document.frame.height, viewport: smaller, atEnd: true)
            #expect(!position.shouldFollow(interim))
            document.setFrameSize(original)
        }
        resize(move == .growth ? shrink : -shrink)
        // The viewport changed before AppKit finished moving the origin.
        // Reproduce that split even on systems that normally finish in one pass.
        #expect(!position.shouldFollow(layout(atEnd: true)))
        let offset: CGFloat
        switch move {
        case .growth:
            offset = document.frame.height - clip.bounds.height
            document.setFrameSize(CGSize(width: document.frame.width, height: document.frame.height + 2 * shrink))
        case .rearmed:
            // An old callback for this same marker must not apply its earlier origin.
            position.cancelResize()
            resize(-shrink)
            #expect(!position.shouldFollow(layout(atEnd: true)))
            offset = origin + shrink / 2
        case .rounded:
            offset = origin
        case .reflow, .reflowHistory:
            // AppKit clamps to the temporary limit. A further one-point
            // move toward history should still pause following.
            offset = origin - 4 - (move == .reflowHistory ? 1 : 0)
        case .justAbove:
            offset = origin - 1
        case .history:
            offset = origin / 2
        case .top:
            offset = 0
        case .liveScroll:
            offset = document.frame.height - clip.bounds.height - 1
        case .partial, .destination:
            offset = origin + shrink / 2
        }
        clip.scroll(to: CGPoint(x: 0, y: offset))
        scroll.reflectScrolledClipView(clip)
        #expect(!position.shouldFollow(layout(atEnd: false)))
        if move == .destination { position.following = false }
        if move == .liveScroll || move == .top {
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        }
        try await afterLayout(view)
        let follows = move == .partial || move == .growth || move == .rounded || move == .reflow
        let expected = follows ? document.frame.height - clip.bounds.height : offset
        #expect(clip.bounds.minY == expected)
        #expect(position.following == follows)
        if move == .top {
            // Verify manual intent independently of the restored destination.
            try #require(clip.bounds.minY == 0)
            let before = document.frame.height
            document.setFrameSize(CGSize(width: document.frame.width, height: before + shrink))
            try #require(document.frame.height > before)
            #expect(!position.shouldFollow(layout(atEnd: false)))
            try await afterLayout(view)
            #expect(clip.bounds.minY == 0)
            #expect(!position.following)
        }
    }

    private final class ReaderDocument: NSView {
        override var isFlipped: Bool { true }
    }

    enum ResizeMove: CaseIterable, Sendable {
        case partial, rounded, justAbove, reflow, reflowHistory, history, destination, liveScroll, rearmed, growth, top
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

extension ChatReaderTests {
    @Observable @MainActor fileprivate final class Panel {
        var width: CGFloat
        var drafts = ChatDrafts()
        var messages: [ChatMessage]

        init(width: CGFloat) {
            self.width = width
            let plots = (1...26).map {
                "Plot \($0). Review the planting date and irrigation window before harvest."
            }.joined(separator: "\n\n")
            let text = """
            Check the nursery schedule

            \(plots)

            Review https://github.com/tools/common/pull/1

            ```html-preview
            <h1>Harvest planner</h1><p>Review the orchard before planting.</p>
            ```

            End of report.
            """
            messages = [ChatMessage(id: "prompt", role: .user, text: text, status: "sent"),
                        ChatMessage(id: "report", role: .assistant, text: text, status: "completed")]
        }
    }

    private struct PanelReader: View {
        let panel: Panel
        var visit: ResumePointsVisit?

        var body: some View {
            ChatTranscriptReader(visit: visit, messages: panel.messages, submissions: panel.drafts) {
                VStack(alignment: .leading, spacing: 20) {
                    ChatMessageRows(messages: panel.messages, lazyHistorySpacing: 20,
                                    resumeViewport: visit == nil ? nil : 550,
                                    restoredMessage: visit?.restoredMessage) { _ in EmptyView() }
                }
                .chatConversationColumn(gutter: .reserved).padding(.vertical, 30)
            }
            .chatMessageSurface()
            .environment(\.askInSideChat, { _ in })
            .frame(width: panel.width, height: 550)
            .id(ObjectIdentifier(panel.drafts))
        }
    }

    // The short HTML report replaces a taller placeholder. An early wheel
    // gesture can be clamped back to the end when WebKit fits the report.
    private func waitForFittedReport(in view: HostedView<PanelReader>) async throws {
        try await view.wait(for: "inline report fitted before scrolling or resizing") {
            guard let web = view.views(WKWebView.self).first else { return false }
            return !web.isLoading && web.estimatedProgress == 1 && (80..<220).contains(web.bounds.height)
        }
    }

    @Test(arguments: [false, true])
    func returningToTheClampedEndResumesFollowingWithoutAnotherResize(restored: Bool) async throws {
        let panel = Panel(width: 553)
        let visit = restored ? ResumePointsVisit(id: "saved", message: "report") : nil
        let view = HostedView(PanelReader(panel: panel, visit: visit), width: 1040, height: 800)
        defer { view.close() }
        try await view.wait(for: "long answer") { !view.views(ChatSelectableText.TextView.self).isEmpty }
        let scroll = try #require(view.views(ChatSelectableText.TextView.self).first?.enclosingScrollView)
        let clip = scroll.contentView
        let document = try #require(scroll.documentView)
        func tail() -> Bool { abs(document.frame.height - clip.bounds.maxY) < 1 }
        func wheel(_ points: CGFloat) async throws {
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                             wheel1: Int32(points), wheel2: 0, wheel3: 0))
            scroll.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
            try await afterLayout(view)
        }
        try await view.wait(for: "opening the conversation") {
            scroll.verticalScroller is AstraScroller && visit?.destination == nil && document.frame.height > clip.bounds.height
        }
        try await afterLayout(view)
        if restored { try await wheel(-document.frame.height) }
        try await waitForFittedReport(in: view)
        try #require(tail())
        try await wheel(9)
        try #require(!tail())
        let before = clip.bounds.width
        panel.width = 620
        try await view.wait(for: "wider viewport") { clip.bounds.width > before }
        try await afterLayout(view)
        try #require(tail(), "Reflow must first clamp the saved passage to the document end")
        try await wheel(clip.bounds.height)
        try #require(!tail())
        try await wheel(-clip.bounds.height)
        try #require(tail())
        let height = document.frame.height
        panel.messages.append(ChatMessage(id: "new", role: .assistant, text: "Another update.", status: "streaming"))
        try await view.wait(for: "new text after returning to the clamped end") { document.frame.height > height }
        try await afterLayout(view)
        #expect(tail(), "A deliberate return must follow the new text at the same width")
    }

    // At 1105 points Side Chat can replace Tasks/Git and the thread list,
    // or just the list. Both wider and narrower reflows must be reversible.
    @Test(arguments: [CGFloat(553), 841])
    func resizingSideChatKeepsTheVisibleParagraphUntilTheReaderMoves(width: CGFloat) async throws {
        let panel = Panel(width: width)
        let view = HostedView(PanelReader(panel: panel), width: 1040, height: 800)
        defer { view.close() }
        func plot(_ index: Int) -> NSTextView? {
            view.views(ChatSelectableText.TextView.self).first { $0.string.hasPrefix("Plot \(index).") }
        }
        try await view.wait(for: "long answer") { plot(15)?.enclosingScrollView != nil }
        let scroll = try #require(plot(15)?.enclosingScrollView)
        let clip = scroll.contentView
        let document = try #require(scroll.documentView)
        func tail() -> Bool { abs(document.frame.height - clip.bounds.maxY) < 1 }
        func resize(_ next: CGFloat) async throws {
            let before = clip.bounds.width
            panel.width = next
            try await view.wait(for: "reflow at \(next)") {
                view.host.layoutSubtreeIfNeeded()
                return clip.bounds.width != before
            }
            try await afterLayout(view)
            // Layout can enqueue the reader's paragraph correction. Let it run
            // before measuring the clip or computing the next wheel delta.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        func scrollTo(_ target: CGFloat) async throws {
            let start = clip.bounds.minY
            // Send a real wheel delta only to this hidden scroll view.
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                             wheel1: Int32(start - target), wheel2: 0, wheel3: 0))
            scroll.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
            try await view.wait(for: "wheel from \(start) to \(target) at width \(clip.bounds.width)") {
                abs(clip.bounds.minY - target) < 2
            }
            try await afterLayout(view)
            #expect(abs(clip.bounds.minY - target) < 2)
        }
        func read(_ index: Int) async throws {
            let row = try #require(plot(index))
            try await scrollTo(row.convert(row.bounds, to: clip).midY)
        }
        func crossesTop(_ index: Int) -> Bool {
            guard let row = plot(index) else { return false }
            let rect = row.convert(row.bounds, to: clip)
            return rect.minY <= clip.bounds.minY && rect.maxY >= clip.bounds.minY
        }
        try await waitForFittedReport(in: view)
        try await view.wait(for: "opening at the end", until: tail)
        try await resize(696)
        #expect(tail())
        // A temporary clamp near the end during a drag must not opt the
        // reader back into following. A real scroll to the end should.
        try await scrollTo(clip.bounds.minY - 9)
        let nearEnd = clip.bounds.minY
        for step: CGFloat in [620, 553, 696] { try await resize(step) }
        #expect(abs(clip.bounds.minY - nearEnd) < 1)
        try await scrollTo(document.frame.height - clip.bounds.height)
        #expect(tail())
        let height = document.frame.height
        panel.messages.append(ChatMessage(id: "more", role: .assistant, text: "Another update.", status: "streaming"))
        try await view.wait(for: "follow the new text") { document.frame.height > height && tail() }
        try await resize(width)
        #expect(tail())

        try await read(15)
        let origin = clip.bounds.minY
        for _ in 0..<3 {
            try await resize(696)
            #expect(crossesTop(15))
            try await resize(width)
            #expect(abs(clip.bounds.minY - origin) < 1)
        }
        try await resize(696)
        #expect(crossesTop(15))
        try await read(10)
        #expect(crossesTop(10))
        try await resize(width)
        #expect(crossesTop(10))

        // A new selection owns its own reader and starts at its own tail.
        panel.drafts = ChatDrafts()
        try await view.wait(for: "different conversation") {
            guard let next = plot(15)?.enclosingScrollView, next !== scroll,
                  let content = next.documentView else { return false }
            return abs(next.contentView.bounds.maxY - content.frame.height) < 1
        }
    }
}
