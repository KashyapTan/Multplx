import Foundation
import Testing
@testable import HostBridge

struct SecretViewerTests {
    @Test func oneAuthenticatedViewerForBothPrivateChannels() throws {
        let owner = WidgetViewerScope()
        let other = WidgetViewerScope()
        let decision = Data(#"{"v":1,"id":"one","op":"settings","action":{"kind":"secret_use","request":{"op":"claim"}}}"#.utf8)
        let first = try #require(try owner.bind(decision, operation: "settings"))
        let object = try #require(try JSONSerialization.jsonObject(with: first) as? [String: Any])
        let action = try #require(object["action"] as? [String: Any])
        #expect(action["viewer"] as? String == owner.id.uuidString)
        #expect(throws: BridgeFailure.self) { try other.bind(first, operation: "settings") }

        let op = "private_https_execute"
        let data = Data(#"{"v":1,"id":"two","op":"private_https_execute","request":{"n":18446744073709551615}}"#.utf8)
        let scoped = try #require(try owner.bind(data, operation: op))
        #expect(scoped.starts(with: data.dropLast()))
        let frame = try #require(try JSONSerialization.jsonObject(with: scoped) as? [String: Any])
        #expect(frame["viewer"] as? String == owner.id.uuidString)
        #expect(throws: BridgeFailure.self) { try other.bind(scoped, operation: op) }
        let malformed = Data(#"{"op":"private_https_execute","viewer":null}"#.utf8)
        #expect(throws: BridgeFailure.self) { try owner.bind(malformed, operation: op) }
        #expect(throws: BridgeFailure.self) { try owner.bind(decision, operation: op) }
        #expect(!HostOperation(nil, ordinary: 15, request: data).readOnly)
        #expect(!HostOperation(nil, ordinary: 15, request: decision).readOnly)
    }
}
