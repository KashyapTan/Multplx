import Foundation
import Testing
@testable import HostBridge

struct HostOperationTests {
    @Test func suggestionReadOutlastsTheHostInspection() {
        let op = HostOperation("read_prompt_suggestion", ordinary: 15)
        #expect(op.readOnly && op.deadline > 125 && op.deadline <= 130)
    }

    @Test func skillViewerIsOnlyADirectDesktopRead() {
        let request = Data(#"{"op":"settings","action":{"kind":"view_skill"}}"#.utf8)
        let operation = HostOperation(nil, ordinary: 15, request: request)
        #expect(operation.readOnly && operation.name == "settings.view_skill")
        #expect(!HostOperation.isApplicationInspection(action: "inspect", operation: "view_skill"))
    }

    @Test func cancelledAndExpiredViewerCallbacksAreOneShot() async {
        let cancelled = ResultSlot<String>()
        cancelled.cancel()
        await #expect(throws: CancellationError.self) {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                #expect(!cancelled.attach(continuation))
            }
        }
        let expired = ResultSlot<String>()
        await #expect(throws: BridgeFailure.self) {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                #expect(expired.attach(continuation))
                expired.finish(.failure(BridgeFailure.timeout))
                expired.finish(.success("late"))
            }
        }
    }

    @Test func relayOverloadAndExitCarryOnlyCorrelationAndCause() throws {
        let busy = try #require(Wire.rejected("test"))
        let frame = try Wire.decode(busy, request: false)
        #expect(frame.type == "error" && frame.id == "test" && frame.relay_exit == nil)
        let duplicate = try #require(Wire.rejected("test", duplicate: true))
        let rejected = try #require(try JSONSerialization.jsonObject(with: duplicate) as? [String: Any])
        #expect(rejected["code"] as? String == "uncertain")
        #expect(rejected["retryable"] as? Bool == false)
        let status = try #require(Wire.rejected("test", status: 75))
        let lost = try Wire.decode(status, request: false)
        #expect(lost.relay_exit == 75 && lost.relay_signal == false)
        #expect(HostOperation("health", ordinary: 20).capacity > HostOperation("read_events", ordinary: 20).capacity)
    }
}
