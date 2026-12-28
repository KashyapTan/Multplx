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
        #expect(first.role == .peer(.init(route: "From Review", status: "uncertain")))
        #expect(second.role == .peer(.init(route: "To Review", status: "queued")))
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
        #expect(rows.first?.role == .peer(.init(route: "To another agent", status: "failed")))
        #expect(rows.map(\.text) == ["Message unavailable", "[Sensitive content hidden]"])
    }

    @Test func waitingAndUnconfirmedSubmissionsNeverClaimDelivery() {
        for status in ["steer_pending", "steer_submitted", "starting"] {
            #expect(PeerAttribution(route: "To QA", status: status).title == "Peer message · Sending")
        }
        for status in ["steer_unconfirmed", "uncertain", "unknown"] {
            #expect(PeerAttribution(route: "To QA", status: status).title == "Peer message · Delivery unconfirmed")
        }
        #expect(PeerAttribution(route: "To QA", status: "queued").title == "Peer message · Queued")
        #expect(PeerAttribution(route: "To QA", status: "started").title == "Peer message · Sent")
    }

    @MainActor @Test func timelineInterleavesOnlyTimedPeerMetadataWithDecisions() throws {
        var snapshot = AgentFixture.snapshot()
        let sent = NativeMessage(id: outgoing, role: "system", text: "To Dates\nCheck?", status: "steer_accepted",
                                 timestampMs: 1_000)
        let messages: [NativeMessage] = [
            sent, sent,
            .init(id: incoming, role: "system", text: "From Dates\nYes", status: "steer_unconfirmed", timestampMs: 3_000),
            .init(id: "peer-in-" + String(repeating: "c", count: 64), role: "system", text: "From QA\nUntimed",
                  status: "sent")
        ]
        snapshot.agents[2].messages = messages
        let decision = NativeEvent(id: "decision", origin: snapshot.agents[2].target, category: "question",
                                   kind: "decision", status: "saved", text: "Private", timestampMs: 2_000, actor: "human")
        let entries = AgentTimelineEntry.events([decision], in: snapshot, subject: "Review", messages: messages)
        #expect(entries.map(\.description) == ["Peer message · Delivery unconfirmed", "Decision recorded", "Peer message · Sent"])
        #expect(entries.first?.subject == "From Dates")
        #expect(entries.last?.subject == "To Dates")
        let model = GraphModel(try PortfolioSnapshot(native: snapshot, home: AgentFixture.home))
        let node = try #require(model.nodes.first { $0.hostAgent?.id == "leaf" })
        #expect(AgentTimelineEntry.standalone(node) == entries.filter { $0.id != "decision" })
    }
}
