import Foundation
import ServiceManagement
import XCTest
@testable import HostBridge

final class BridgeTests: XCTestCase {
    func testNoAutomaticFallbackOrTakeover() {
        let allowed = BackgroundStatus.resolve(.enabled, choice: .on)
        XCTAssertTrue(allowed.allowsConnection)
        XCTAssertFalse(allowed.allowsForeground)
        XCTAssertTrue(allowed.canDisable)
        let off = BackgroundStatus.resolve(.notRegistered, choice: .off)
        XCTAssertTrue(off.canEnable && off.allowsForeground)
        XCTAssertFalse(off.allowsConnection)
        for state in [SMAppService.Status.enabled, .notRegistered, .requiresApproval, .notFound] {
            for choice in [Choice.on, .off, .foreign, .disabling] {
                let status = BackgroundStatus.resolve(state, choice: choice)
                XCTAssertEqual(status.allowsForeground, state == .notRegistered && choice == .off)
                XCTAssertEqual(status.allowsConnection, state == .enabled && choice == .on)
                if choice == .foreign { XCTAssertFalse(status.canDisable) }
            }
        }
        XCTAssertTrue(BackgroundStatus.resolve(.requiresApproval, choice: .on).requiresApproval)
    }

    func testRequirementsCompileAndRejectAdHocRegistration() async throws {
        for dev in [true, false] {
            let id = dev ? ServiceIdentity.development : ServiceIdentity.production
            let rule = try ServiceIdentity.rule(identifier: id, team: "ABCDEFGHI1", dev: dev)
            XCTAssertTrue(rule.contains(dev ? ".1.9]" : ".1.13]"))
            _ = try ServiceIdentity.compile(rule + " and cdhash H\"" + String(repeating: "0", count: 40) + "\"")
        }
        XCTAssertThrowsError(try ServiceIdentity.rule(identifier: "app", team: " TEAM ", dev: true))
        // This test process has no signed Multplx bundle or Mach service.
        let host = BackgroundHost()
        XCTAssertFalse(host.status.canEnable)
        XCTAssertFalse(host.status.allowsConnection)
        XCTAssertTrue(host.status.allowsForeground)
        do { _ = try await host.exchange(Data()); XCTFail("No registration") }
        catch { XCTAssertTrue(error is BridgeFailure) }
    }

    func testWireRejectsExtraFramesVersionsAndUnboundedPayloads() throws {
        let valid = Data(#"{"v":1,"op":"hello","id":"a"}"#.utf8)
        XCTAssertEqual(try Wire.decode(valid, request: true).id, "a")
        for data in [Data(), valid + [10] + valid, valid + [13], Data(repeating: 1, count: Wire.limit + 1),
                     Data(#"{"v":2,"op":"hello","id":"a"}"#.utf8), Data(#"{"v":1,"op":"hello"}"#.utf8)] {
            XCTAssertThrowsError(try Wire.decode(data, request: true))
        }
        XCTAssertThrowsError(try Wire.decode(valid, request: false))
        XCTAssertThrowsError(try Wire.decode(Data(#"{"v":1,"type":"event","cursor":1}"#.utf8), request: false))
        let event = Data(#"{"v":1,"type":"event","cursor":1,"owner_id":"owner"}"#.utf8)
        XCTAssertEqual(try Wire.decode(event, request: false).cursor, 1)
    }

    func testPresentationPreservesRecoveryAndLargeIntegers() throws {
        func snapshot(_ mode: String) -> Data {
            Data("""
            {"v":1,"id":"s","type":"snapshot","snapshot":{"home_id":"h","owner_id":"o","service":"\(mode)","cursor":18446744073709551615}}
            """.utf8)
        }
        XCTAssertEqual(try Wire.present(snapshot("recovery")), snapshot("recovery"))
        XCTAssertThrowsError(try Wire.present(snapshot("background")))
        let result = String(decoding: try Wire.present(snapshot("foreground")), as: UTF8.self)
        XCTAssertTrue(result.contains("18446744073709551615"))
        XCTAssertTrue(result.contains("background"))
    }
}
