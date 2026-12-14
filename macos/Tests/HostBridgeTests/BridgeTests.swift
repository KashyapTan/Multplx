import Foundation
import ServiceManagement
import Testing
@testable import HostBridge

struct BridgeTests {
    @Test func testNoAutomaticFallbackOrTakeover() {
        let allowed = BackgroundStatus.resolve(.enabled, choice: .on)
        #expect(allowed.allowsConnection)
        #expect(!allowed.allowsForeground)
        #expect(allowed.canDisable)
        let off = BackgroundStatus.resolve(.notRegistered, choice: .off)
        #expect(off.canEnable && off.allowsForeground)
        #expect(!off.allowsConnection)
        for state in [SMAppService.Status.enabled, .notRegistered, .requiresApproval, .notFound] {
            for choice in [Choice.on, .off, .foreign, .disabling] {
                let status = BackgroundStatus.resolve(state, choice: choice)
                #expect(status.allowsForeground == (state == .notRegistered && choice == .off))
                #expect(status.allowsConnection == (state == .enabled && choice == .on))
                if choice == .foreign { #expect(!status.canDisable) }
            }
        }
        #expect(BackgroundStatus.resolve(.requiresApproval, choice: .on).requiresApproval)
    }

    @Test func testRequirementsCompileAndRejectAdHocRegistration() async throws {
        for dev in [true, false] {
            let id = dev ? ServiceIdentity.development : ServiceIdentity.production
            let rule = try ServiceIdentity.rule(identifier: id, team: "ABCDEFGHI1", dev: dev)
            #expect(rule.contains(dev ? ".1.9]" : ".1.13]"))
            _ = try ServiceIdentity.compile(rule + " and cdhash H\"" + String(repeating: "0", count: 40) + "\"")
        }
        #expect(throws: (any Error).self) { try ServiceIdentity.rule(identifier: "app", team: " TEAM ", dev: true) }
        // This test process has no signed Multplx bundle or Mach service.
        let host = BackgroundHost()
        #expect(!host.status.canEnable)
        #expect(!host.status.allowsConnection)
        #expect(host.status.allowsForeground)
        do { _ = try await host.exchange(Data()); Issue.record("No registration") }
        catch { #expect(error is BridgeFailure) }
    }

    @Test func testWireRejectsExtraFramesVersionsAndUnboundedPayloads() throws {
        let valid = Data(#"{"v":1,"op":"hello","id":"a"}"#.utf8)
        #expect(try Wire.decode(valid, request: true).id == "a")
        for data in [Data(), valid + [10] + valid, valid + [13], Data(repeating: 1, count: Wire.limit + 1),
                     Data(#"{"v":2,"op":"hello","id":"a"}"#.utf8), Data(#"{"v":1,"op":"hello"}"#.utf8)] {
            #expect(throws: (any Error).self) { try Wire.decode(data, request: true) }
        }
        #expect(throws: (any Error).self) { try Wire.decode(valid, request: false) }
        #expect(throws: (any Error).self) { try Wire.decode(Data(#"{"v":1,"type":"event","cursor":1}"#.utf8), request: false) }
        let event = Data(#"{"v":1,"type":"event","cursor":1,"owner_id":"owner"}"#.utf8)
        #expect(try Wire.decode(event, request: false).cursor == 1)
    }

    @Test func testPresentationPreservesRecoveryAndLargeIntegers() throws {
        func snapshot(_ mode: String) -> Data {
            Data("""
            {"v":1,"id":"s","type":"snapshot","snapshot":{"home_id":"h","owner_id":"o","service":"\(mode)","cursor":18446744073709551615}}
            """.utf8)
        }
        #expect(try Wire.present(snapshot("recovery")) == snapshot("recovery"))
        #expect(throws: (any Error).self) { try Wire.present(snapshot("background")) }
        let result = String(decoding: try Wire.present(snapshot("foreground")), as: UTF8.self)
        #expect(result.contains("18446744073709551615"))
        #expect(result.contains("background"))
    }
}

private final class Answer<T>: @unchecked Sendable {
    private let ready = DispatchSemaphore(value: 0)
    private var value: T?

    func send(_ result: T) {
        value = result
        ready.signal()
    }

    func wait() throws -> T {
        guard ready.wait(timeout: .now() + 5) == .success, let value else { throw BridgeFailure.interrupted }
        return value
    }
}

private final class AnonymousService: NSObject, NSXPCListenerDelegate {
    let relay: HostRelay
    let attached = Answer<Viewer>()

    init(_ relay: HostRelay) { self.relay = relay }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard ServiceIdentity.accepts(connection) else { return false }
        connection.exportedInterface = NSXPCInterface(with: HostRPC.self)
        let viewer = Viewer(connection: connection, relay: relay, fingerprint: "installed")
        connection.remoteObjectInterface = NSXPCInterface(with: ViewerRPC.self)
        connection.exportedObject = viewer
        attached.send(viewer)
        connection.resume()
        return true
    }
}

private final class SlowViewer: NSObject, ViewerRPC {
    let next = Answer<(UInt64, () -> Void)>()

    func changed(_ owner: String, cursor: UInt64, acknowledge: @escaping () -> Void) {
        next.send((cursor, acknowledge))
    }
}

extension BridgeTests {
    @Test func testSlowViewerReceivesOnlyLatestCursor() throws {
        let relay = HostRelay(launch: { throw BridgeFailure.unavailable }, changed: { _, _ in }, lost: {})
        let delegate = AnonymousService(relay)
        let listener = NSXPCListener.anonymous()
        listener.delegate = delegate
        listener.resume()
        defer { listener.invalidate(); withExtendedLifetime(delegate) {} }
        let receiver = SlowViewer()
        let client = NSXPCConnection(listenerEndpoint: listener.endpoint)
        client.remoteObjectInterface = NSXPCInterface(with: HostRPC.self)
        client.exportedInterface = NSXPCInterface(with: ViewerRPC.self)
        client.exportedObject = receiver
        client.resume()
        defer { client.invalidate() }
        let confirmed = Answer<Bool>()
        let proxy = try #require(client.remoteObjectProxy as? HostRPC)
        proxy.identify("installed") { confirmed.send($0) }
        #expect(try confirmed.wait())
        let viewer = try delegate.attached.wait()
        viewer.offer("owner", 1)
        let first = try receiver.next.wait()
        #expect(first.0 == 1)
        for cursor in 2...500 { viewer.offer("owner", UInt64(cursor)) }
        first.1()
        let last = try receiver.next.wait()
        #expect(last.0 == 500)
        last.1()
    }

    @Test func testPersistedDisableFenceAndGeneration() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            .resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: dir) }
        func pref(_ generation: String) -> Preference {
            Preference(ServiceIdentity(appID: "test", fingerprint: generation, appRequirement: "",
                                       serviceRequirement: "", executable: dir,
                                       home: dir.appending(path: "Workspace"), bundleURL: dir))
        }
        let preference = pref("current")
        let lock = try ModeLock(preference.directory)
        defer { withExtendedLifetime(lock) {} }
        #expect(preference.choice == .off)
        try preference.set(.on)
        #expect(preference.choice == .on)
        #expect(pref("other").choice == .foreign)
        #expect(throws: BridgeFailure.self) { try ModeLock(preference.directory) }
        try preference.set(.disabling)
        #expect(pref("current").choice == .disabling)
        try preference.set(.off)
        #expect(preference.choice == .off)
    }

    @Test func testRealProcessReconnectAndScopedQuit() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["MX_TEST_PRIVATE_HOST"]
                ?? env["MX_MAC_TEST_BUNDLE"].map({ $0 + "/Contents/MacOS/multplx-host" })
        else { throw BridgeFailure.unavailable }
        let parent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            .resolvingSymlinksInPath()
        let home = parent.appending(path: "Workspace")
        let mode = parent.appending(path: "Background")
        defer { try? FileManager.default.removeItem(at: parent) }
        let relay = HostRelay(launch: {
            HostLaunch(executable: URL(filePath: path).resolvingSymlinksInPath(),
                       home: home, lease: try ModeLock(mode))
        }, changed: { _, _ in }, lost: {})
        // Exercise real NSXPC serialization and lifetime without registering
        // anything. Anonymous endpoints do not prove distribution signatures.
        let delegate = AnonymousService(relay)
        let listener = NSXPCListener.anonymous()
        listener.delegate = delegate
        listener.resume()
        defer { listener.invalidate(); withExtendedLifetime(delegate) {} }

        func connect() throws -> (NSXPCConnection, HostRPC) {
            let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
            connection.remoteObjectInterface = NSXPCInterface(with: HostRPC.self)
            connection.resume()
            guard let remote = connection.remoteObjectProxy as? HostRPC else { throw BridgeFailure.invalid }
            return (connection, remote)
        }
        func verify(_ remote: HostRPC, _ proof: String) throws -> Bool {
            let result = Answer<Bool>()
            remote.identify(proof) { result.send($0) }
            return try result.wait()
        }
        func exchange(_ remote: HostRPC, _ op: String, target: [String: Any]? = nil) throws -> Data? {
            var body: [String: Any] = ["id": UUID().uuidString, "v": 1, "op": op]
            body["target"] = target
            let bytes = try JSONSerialization.data(withJSONObject: body)
            let result = Answer<Data?>()
            remote.exchange(bytes) { result.send($0) }
            return try result.wait()
        }
        func hello(_ remote: HostRPC) throws -> [String: Any] {
            guard let data = try exchange(remote, "hello"),
                  let object = try JSONSerialization.jsonObject(with: Wire.present(data)) as? [String: Any],
                  let snapshot = object["snapshot"] as? [String: Any],
                  let agents = snapshot["agents"] as? [[String: Any]],
                  let target = agents.first?["target"] as? [String: Any] else { throw BridgeFailure.invalid }
            return target
        }
        let (first, firstPeer) = try connect()
        #expect(try verify(firstPeer, "other-install") == false)
        #expect(try exchange(firstPeer, "hello") == nil)
        #expect(!FileManager.default.fileExists(atPath: home.path))
        #expect(try verify(firstPeer, "installed"))
        #expect(ServiceIdentity.accepts(first))
        #expect(try exchange(firstPeer, "snapshot") == nil)
        let before = try hello(firstPeer)
        first.invalidate()
        #expect(throws: (any Error).self) { try ModeLock(mode) }
        let (second, secondPeer) = try connect()
        defer { second.invalidate() }
        #expect(try verify(secondPeer, "installed"))
        let after = try hello(secondPeer)
        #expect(before["owner_id"] as? String == after["owner_id"] as? String)
        var stale = after
        stale["owner_id"] = "another-owner"
        guard let rejected = try exchange(secondPeer, "quit", target: stale) else { throw BridgeFailure.invalid }
        #expect(try Wire.decode(rejected, request: false).type == "error")
        #expect(throws: (any Error).self) { try ModeLock(mode) }
        guard let accepted = try exchange(secondPeer, "quit", target: after) else { throw BridgeFailure.invalid }
        #expect(try Wire.decode(accepted, request: false).type == "receipt")
        _ = try ModeLock(mode)
    }
}
