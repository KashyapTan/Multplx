import Foundation
import Testing
@testable import Multplx

/// Rust checks byte-for-byte encoding of these same records. Decode with the
/// shipping app models so a field rename cannot silently drop a capability.
@MainActor
struct HostWireFixturesTests {
    private func lines(_ name: String) throws -> [Data] {
        let root = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appending(path: "crates/multplx-host/tests/fixtures/\(name).ndjson")
        return try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline).map { Data($0.utf8) }
    }

    private struct Events: Decodable { let page: NativeEventPage }
    private struct Progress: Decodable { let value: LibraryProgress }
    private struct Inventory: Decodable { let value: MCPInventory }
    private struct Health: Decodable {
        struct State: Decodable {
            let home_id, owner_id: String
            let cursor: UInt64
        }
        let value: State
    }

    @Test func decodesLegacyAndCurrentHostFrames() throws {
        let decoder = JSONDecoder()
        var frames: [String: Data] = [:]
        for data in try lines("frames") {
            let frame = try NativeFrame.decode(data)
            try frame.snapshot?.validate()
            if let id = frame.id {
                frames[id] = data
            } else {
                #expect(frame.type == "event")
            }
        }
        let legacy = try NativeFrame.decode(#require(frames["hello"]))
        #expect(legacy.snapshot?.nativeRevision == nil)
        #expect(legacy.snapshot?.agents.last?.graphHidden == false)
        let frame = try NativeFrame.decode(#require(frames["snapshot"]))
        let current = try #require(frame.snapshot)
        #expect(current.nativeRevision == 7)
        let child = try #require(current.agents.last)
        #expect(child.graphHidden && !child.archived)
        #expect(child.retirementBlocker != nil && child.completionBlocker != nil && child.cancellationBlocker != nil)
        #expect(child.queue.first?.clientMessageID == "send")
        #expect(child.queue.first?.userEditable == true)
        #expect(current.providers.first?.executionBlockReason == "workspace_changed")
        #expect(current.providers.first?.recoveryExpected == "fixture-token")
        let cached = try JSONEncoder().encode(current)
        #expect(!String(decoding: cached, as: UTF8.self).contains("fixture-token"))
        let health = try decoder.decode(Health.self, from: #require(frames["health"])).value
        #expect(health.owner_id == current.ownerID && health.home_id == current.homeID && health.cursor == current.cursor)
        let receipt = try decoder.decode(NativeReceipt.self, from: #require(frames["inspect_send"]))
        #expect(receipt.status == "saved")
        let progress = try decoder.decode(Progress.self, from: #require(frames["native_progress"])).value
        let inventory = try decoder.decode(Inventory.self, from: #require(frames["mcp_page"])).value
        #expect(inventory.nativeRevision == progress.nativeRevision)
        #expect(inventory.nativeDiscovery == progress.nativeDiscovery)
        #expect(inventory.servers.first?.effective?["available"] == [child.id])
        let page = try decoder.decode(Events.self, from: #require(frames["read_events"])).page
        let review = try #require(page.events.first?.applicationAction)
        #expect(page.counts == current.inboxCounts)
        #expect(review.conversationID == child.id)
        #expect(review.operation == "restore_to_graph")
    }

    @Test func encodesTargetlessHealthAndExactAssignmentActions() throws {
        struct Envelope: Decodable {
            let id, op: String
            let target: NativeTarget?
        }
        let decoder = JSONDecoder()
        let requests = try lines("requests").map { try decoder.decode(Envelope.self, from: $0) }
        #expect(requests.filter { $0.target == nil }.map(\.op).sorted() == ["health", "hello", "snapshot"])
        let health = try #require(requests.first { $0.op == "health" })
        let data = try NativeRequest(id: health.id, operation: health.op, payload: NativeEmpty()).bytes()
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(fields.keys.sorted() == ["id", "op", "v"])
        for op in ["hide_from_graph", "restore_to_graph", "complete"] {
            let request = try #require(requests.first { $0.op == op })
            let target = try #require(request.target)
            let data = try NativeRequest(id: request.id, operation: op, payload: NativeTargetPayload(target: target)).bytes()
            let roundTrip = try decoder.decode(Envelope.self, from: data)
            #expect(roundTrip.target == target && roundTrip.op == op && roundTrip.id == request.id)
        }
    }
}
