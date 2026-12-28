import Foundation
import Testing
@testable import Multplx

struct PeerMessageTests {
    private let incoming = "peer-in-" + String(repeating: "a", count: 64)
    private let outgoing = "peer-out-" + String(repeating: "b", count: 64)

    @Test func scopedChatShowsEachPeerOnceWithoutGivingItUserActions() throws {
        var agent = ChatFixture.agent("worker")
        let body = "From You\n**Approve?**\n[open](file:///fixture)"
        let received = NativeMessage(id: incoming, role: "system", text: "From Review\n" + body,
                                     status: "uncertain", timestampMs: 1_000)
        agent.messages = [
            .init(id: "request", role: "user", text: "Check the report", status: "sent"),
            .init(id: "run:tool:1", role: "system", text: "File read", status: "completed"),
            received, received,
            .init(id: outgoing, role: "system", text: "To Review\nChecking.", status: "queued"),
            .init(id: "answer", role: "assistant", text: "Checked", status: "completed")
        ]
        agent.queue = [.init(id: incoming + "@2", text: received.text, held: false, routed: true)]
        let rows = ChatTranscript.rows(for: agent)
        #expect(rows.map(\.id) == ["request", "activity:run:tool:1", incoming, outgoing, "answer"])
        let first = try #require(rows.first { $0.id == incoming })
        let second = try #require(rows.first { $0.id == outgoing })
        #expect(first.role == .peer(.init(direction: .incoming, name: "Review", status: "uncertain")))
        #expect(second.role == .peer(.init(direction: .outgoing, name: "Review", status: "queued")))
        #expect(first.text == body && second.text == "Checking.")
        #expect(first.timestamp == Date(timeIntervalSince1970: 1))
        #expect(!agent.queue[0].userEditable)
        for row in [first, second] {
            #expect(ChatReplay.unavailableReason(for: row) != nil)
            #expect(!row.needsRecovery && !row.inQueue && !row.allowsVisualizations)
        }
        #expect(ChatTranscript.recent(rows).map(\.id) == ["request", "answer"])
    }

    @Test func onlyExactHostMarkersSupplyPeerAttribution() {
        let text = "From Review\nQuestion"
        for role in ["user", "assistant", "internal"] {
            #expect(NativeMessage(id: incoming, role: role, text: text, status: "completed").peerNotice == nil)
        }
        for id in ["parent", "peer-in-", incoming + ":tool:1", incoming + "f", outgoing.uppercased(),
                   "peer-in-" + String(repeating: "x", count: 64)] {
            #expect(NativeMessage(id: id, role: "system", text: text, status: "completed").peerNotice == nil)
        }
        var agent = ChatFixture.agent()
        agent.messages = [
            .init(id: outgoing, role: "system", text: text, status: "failed"),
            .init(id: incoming, role: "system", text: "From QA\ntoken=hidden", status: "sent")
        ]
        let rows = ChatTranscript.rows(for: agent)
        #expect(rows.first?.role == .peer(.init(direction: .outgoing, name: "another agent", status: "failed")))
        #expect(rows.map(\.text) == ["Message unavailable", "[Sensitive content hidden]"])
    }

    @Test func successfulMessagesKeepDeliveryMetadataOffTheChatCaption() throws {
        for status in ["started", "sent", "completed", "steer_accepted"] {
            let inbound = NativeMessage(id: incoming, role: "system", text: "From QA Team\nTo Other", status: status)
            let outbound = NativeMessage(id: outgoing, role: "system", text: "To QA Team\nFrom Other", status: status)
            let received = try #require(inbound.peerNotice?.attribution)
            let sent = try #require(outbound.peerNotice?.attribution)
            #expect(received.caption == "From QA Team")
            #expect(sent.caption == "To QA Team")
            #expect(received.metadata(at: nil) == "Peer message from QA Team · Received")
            #expect(sent.metadata(at: nil) == "Peer message to QA Team · Sent")
            let date = Date(timeIntervalSince1970: 1_000)
            #expect(sent.metadata(at: date).hasSuffix(date.formatted(date: .abbreviated, time: .standard)))
        }
    }

    @Test func pendingFailedAndUnconfirmedStatesStayVisible() {
        let labels = ["steer_pending": "Sending", "steer_submitted": "Sending", "starting": "Sending",
                      "queued": "Queued", "steer_rejected": "Rejected", "failed": "Failed",
                      "interrupted": "Interrupted", "cancelled": "Cancelled", "steer_unconfirmed": "Delivery unconfirmed",
                      "uncertain": "Delivery unconfirmed", "unknown": "Delivery unconfirmed"]
        for (status, label) in labels {
            let peer = PeerAttribution(direction: .outgoing, name: "QA", status: status)
            #expect(peer.caption == "To QA · " + label)
            #expect(peer.metadata(at: nil) == "Peer message to QA · " + label)
        }
    }

    @MainActor @Test func timelineInterleavesOnlyTimedPeerMetadataWithDecisions() throws {
        var snapshot = AgentFixture.snapshot()
        let sent = NativeMessage(id: outgoing, role: "system", text: "To Dates\nCheck?", status: "steer_accepted",
                                 timestampMs: 1_000)
        let pending = NativeMessage(id: "peer-in-" + String(repeating: "d", count: 64), role: "system",
                                    text: "From QA\nIs it done?", status: "steer_unconfirmed", timestampMs: 1_500)
        let messages: [NativeMessage] = [
            sent, sent, pending,
            .init(id: incoming, role: "system", text: "From Dates\nYes", status: "completed", timestampMs: 3_000),
            .init(id: "peer-in-" + String(repeating: "c", count: 64), role: "system", text: "From QA\nUntimed",
                  status: "sent")
        ]
        snapshot.agents[2].messages = messages
        let decision = NativeEvent(id: "decision", origin: snapshot.agents[2].target, category: "question",
                                   kind: "decision", status: "saved", text: "Private", timestampMs: 2_000, actor: "human")
        let entries = AgentTimelineEntry.events([decision], in: snapshot, subject: "Review", messages: messages)
        #expect(entries.map(\.id) == [incoming, decision.id, pending.id, outgoing])
        #expect(entries.map(\.description) == ["Message from Dates", "Decision recorded", "Message from QA", "Message to Dates"])
        #expect(entries.first?.subject == "Received")
        #expect(entries.first { $0.id == pending.id }?.subject == "Delivery unconfirmed")
        #expect(entries.last?.subject == "Sent")
        let model = GraphModel(try PortfolioSnapshot(native: snapshot, home: AgentFixture.home))
        let node = try #require(model.nodes.first { $0.hostAgent?.id == "leaf" })
        #expect(AgentTimelineEntry.standalone(node) == entries.filter { $0.id != "decision" })
    }
}
