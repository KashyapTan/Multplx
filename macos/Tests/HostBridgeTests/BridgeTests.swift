import CryptoKit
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
                let signed = BackgroundStatus.resolve(state, choice: choice, verifiedAgent: true)
                let fresh = choice == .off && (state == .notRegistered || state == .notFound)
                #expect(signed.canEnable == fresh)
                #expect(signed.allowsForeground == fresh)
                #expect(signed.allowsConnection == (state == .enabled && choice == .on))
                if choice == .foreign { #expect(!signed.canDisable) }
            }
        }
        #expect(BackgroundStatus.resolve(.requiresApproval, choice: .on).requiresApproval)
    }

    @Test func testMissingOrAlteredJobCannotQualifyForFirstRun() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let label = ServiceIdentity.development + ".service"
        func valid(_ overrides: [String: Any]) throws -> Bool {
            var job: [String: Any] = ["Label": label, "BundleProgram": "Contents/MacOS/MultplxService",
                                     "MachServices": [label: true], "LimitLoadToSessionType": "Aqua"]
            job.merge(overrides) { _, replacement in replacement }
            try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0).write(to: file)
            return ServiceIdentity.validAgent(file, label: label)
        }
        #expect(!ServiceIdentity.validAgent(file, label: label))
        #expect(try valid([:]))
        for change: [String: Any] in [["Label": "foreign"], ["BundleProgram": "/tmp/untrusted"],
                                      ["MachServices": ["foreign": true]], ["MachServices": [label: false]],
                                      ["MachServices": [label: 1]], ["LimitLoadToSessionType": "LoginWindow"],
                                      ["KeepAlive": true], ["RunAtLoad": true]] {
            #expect(try valid(change) == false)
        }
        #expect(!BackgroundStatus.resolve(.notFound, choice: .off).canEnable)
    }

    @Test func testRunningProcessUsesOnlyItsOwnSealedImage() throws {
        let app = URL(filePath: "/Applications/Multplx.app", directoryHint: .isDirectory)
        let bin = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let gui = bin.appendingPathComponent("Multplx")
        let agent = bin.appendingPathComponent("MultplxService")
        #expect(try BundleManifest.runningImage(in: app, executable: gui) == app)
        #expect(try BundleManifest.runningImage(in: app, executable: agent) == agent)
        for other: URL? in [nil, bin.appendingPathComponent("multplx-host"),
                           URL(filePath: "/tmp/Other.app/Contents/MacOS/MultplxService")] {
            #expect(throws: (any Error).self) {
                try BundleManifest.runningImage(in: app, executable: other)
            }
        }
    }

    @Test func testRequirementsCompileAndRejectAdHocRegistration() async throws {
        for dev in [true, false] {
            let id = dev ? ServiceIdentity.development : ServiceIdentity.production
            let rule = try ServiceIdentity.rule(identifier: id, team: "ABCDEFGHI1", dev: dev)
            let prefix = "1.2.840.113635.100.6."
            let issuer = dev ? "2.1" : "2.6"
            let leaf = dev ? "1.12" : "1.13"
            #expect(rule.contains(#"anchor apple generic and identifier "\#(id)""#))
            #expect(rule.contains(#"certificate leaf[subject.OU] = "ABCDEFGHI1""#))
            #expect(rule.contains("certificate 1[field.\(prefix)\(issuer)] exists"))
            #expect(rule.contains("certificate leaf[field.\(prefix)\(leaf)] exists"))
            #expect(!rule.contains(dev ? ".1.13]" : ".1.12]"))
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

    var hasReply: Bool {
        guard ready.wait(timeout: .now()) == .success else { return false }
        ready.signal()
        return true
    }

    func wait(_ phase: String = #function, line: Int = #line) throws -> T {
        guard ready.wait(timeout: .now() + 5) == .success, let value else {
            // Only the fixture operation and call site, never request or reply contents.
            print("Bridge fixture reply timed out for \(phase) at BridgeTests.swift:\(line)")
            throw BridgeFailure.interrupted
        }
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

    // Match the Rust shutdown fixture. Update shutdown needs a known app
    // generation even when the test host is a standalone Cargo binary.
    private func bundledHost(_ path: String, in directory: URL) throws -> URL {
        let contents = directory.appending(path: "Private.app/Contents")
        let mac = contents.appending(path: "MacOS")
        let resources = contents.appending(path: "Resources")
        try FileManager.default.createDirectory(at: mac, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let host = mac.appending(path: "multplx-host")
        try FileManager.default.copyItem(at: URL(filePath: path).resolvingSymlinksInPath(), to: host)
        try Data("test client".utf8).write(to: mac.appending(path: "Multplx"))
        try Data("test service".utf8).write(to: mac.appending(path: "MultplxService"))
        var files = [String: String]()
        for name in ["multplx-host", "MultplxService"] {
            let data = try Data(contentsOf: mac.appending(path: name), options: .mappedIfSafe)
            files["MacOS/" + name] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        let manifest: [String: Any] = [
            "identifier": "com.kashyaptan.multplx.tests", "version": "1", "build": 1, "channel": "testing",
            "protocolMin": 1, "protocolMax": 1, "schemaMin": 1, "schemaMax": 1, "files": files
        ]
        try JSONSerialization.data(withJSONObject: manifest)
            .write(to: resources.appending(path: "RuntimeManifest.json"))
        return host
    }

    @Test(.serialized, arguments: ["quit", "quit_confirmed", "quit_for_update"])
    func testRealProcessReconnectAndScopedQuit(operation: String) throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["MX_TEST_PRIVATE_HOST"]
                ?? env["MX_MAC_TEST_BUNDLE"].map({ $0 + "/Contents/MacOS/multplx-host" })
        else { throw BridgeFailure.unavailable }
        let parent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            .resolvingSymlinksInPath()
        let home = parent.appending(path: "Workspace")
        let mode = parent.appending(path: "Background")
        defer { try? FileManager.default.removeItem(at: parent) }
        let executable = try bundledHost(path, in: parent)
        let relay = HostRelay(launch: {
            HostLaunch(executable: executable, home: home, lease: try ModeLock(mode))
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
        func verify(_ remote: HostRPC, _ proof: String, line: Int = #line) throws -> Bool {
            let result = Answer<Bool>()
            remote.identify(proof) { result.send($0) }
            return try result.wait("identify", line: line)
        }
        func exchange(_ remote: HostRPC, _ op: String, target: [String: Any]? = nil,
                      cursor: UInt64? = nil, id: String = UUID().uuidString, line: Int = #line) throws -> Data? {
            var body: [String: Any] = ["id": id, "v": 1, "op": op]
            body["target"] = target
            body["cursor"] = cursor
            let bytes = try JSONSerialization.data(withJSONObject: body)
            let result = Answer<Data?>()
            remote.exchange(bytes) { result.send($0) }
            return try result.wait(op, line: line)
        }
        func hello(_ remote: HostRPC, line: Int = #line) throws -> (target: [String: Any], cursor: UInt64?) {
            guard let data = try exchange(remote, "hello", line: line),
                  let object = try JSONSerialization.jsonObject(with: Wire.present(data)) as? [String: Any],
                  let snapshot = object["snapshot"] as? [String: Any],
                  let agents = snapshot["agents"] as? [[String: Any]],
                  let target = agents.first?["target"] as? [String: Any],
                  let cursor = snapshot["cursor"] as? UInt64 else { throw BridgeFailure.invalid }
            return (target, operation == "quit" ? nil : cursor)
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
        #expect(before.target["owner_id"] as? String == after.target["owner_id"] as? String)
        var stale = after.target
        stale["owner_id"] = "another-owner"
        let rejected = try #require(try exchange(secondPeer, operation, target: stale, cursor: after.cursor))
        #expect(try Wire.decode(rejected, request: false).type == "error")
        if let cursor = after.cursor {
            let moved = try #require(try exchange(secondPeer, operation, target: after.target, cursor: cursor + 1))
            let refused = try JSONSerialization.jsonObject(with: moved) as? [String: Any]
            #expect(refused?["code"] as? String == "stale_target")
        }
        #expect(throws: (any Error).self) { try ModeLock(mode) }
        let id = UUID().uuidString
        let accepted = try #require(try exchange(secondPeer, operation, target: after.target, cursor: after.cursor, id: id))
        let receipt = try JSONSerialization.jsonObject(with: accepted) as? [String: Any]
        #expect(receipt?["id"] as? String == id)
        #expect(receipt?["status"] as? String == "saved")
        #expect(try exchange(secondPeer, "hello") == nil)
        _ = try ModeLock(mode)

        // A new authorized viewer can reopen the workspace. Replaying the
        // old receipt must neither stop the new owner nor wedge admissions.
        let (third, thirdPeer) = try connect()
        defer { third.invalidate() }
        #expect(try verify(thirdPeer, "installed"))
        let reopened = try hello(thirdPeer)
        #expect(reopened.target["owner_id"] as? String != after.target["owner_id"] as? String)
        let replay = try exchange(thirdPeer, operation, target: after.target, cursor: after.cursor, id: id)
        if let replay { #expect(try Wire.decode(replay, request: false).type == "error") }
        #expect(throws: (any Error).self) { try ModeLock(mode) }
        let final = try #require(try exchange(thirdPeer, operation, target: reopened.target, cursor: reopened.cursor))
        #expect(try Wire.decode(final, request: false).type == "receipt")
        _ = try ModeLock(mode)
    }
}

extension BridgeTests {
    enum Shutdown: CaseIterable {
        case exitFirst, eofFirst, failed, cancelled, malformed
    }

    // A child can finish before its last frame is decoded, or close stdout
    // while it is still running. Control those boundaries without sleeps.
    @Test(.serialized, arguments: Shutdown.allCases)
    func testShutdownRequiresDrainedOutputAndCleanExit(_ scenario: Shutdown) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        let mode = root.appending(path: "Background")
        let executable = root.appending(path: "peer")
        let receipt = #"{"v":1,"id":"stop","type":"receipt","status":"saved"}"#
        let reply = "echo '\(receipt)'"
        let finish: String
        switch scenario {
        case .exitFirst:
            finish = """
            echo '{"v":1,"type":"event","owner_id":"owner","cursor":'$$'}'
            read -r proceed < gate
            \(reply)
            """
        case .eofFirst:
            finish = """
            \(reply)
            exec 1>&-
            if read -r unexpected; then exit 2; fi
            echo ready > ready
            read -r proceed < gate
            """
        case .failed: finish = "\(reply)\nexit 3"
        case .cancelled: finish = "\(reply)\nkill -TERM $$"
        case .malformed: finish = #"echo '{"v":1,"type":"receipt"}'"#
        }
        let script = """
        #!/bin/sh
        set -eu
        read -r hello
        echo '{"v":1,"id":"hello","type":"snapshot","snapshot":{"owner_id":"owner"}}'
        read -r shutdown
        \(finish)
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        func fifo(_ name: String) throws -> FileHandle {
            let path = root.appending(path: name).path
            try #require(mkfifo(path, 0o600) == 0)
            let fd = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
            try #require(fd >= 0)
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        let gate = try fifo("gate")
        let ready = try fifo("ready")
        let pid = Answer<pid_t>()
        let drain = DispatchSemaphore(value: 0)
        let lost = Answer<Bool>()
        let relay = HostRelay(launch: {
            HostLaunch(executable: executable, home: root, lease: try ModeLock(mode))
        }, changed: { _, cursor in
            pid.send(pid_t(cursor))
            if drain.wait(timeout: .now() + 5) != .success { Issue.record("Output gate was never released") }
        }, lost: { lost.send(true) })
        let hello = Answer<Data?>()
        relay.exchange(Data(#"{"v":1,"id":"hello","op":"hello"}"#.utf8)) { hello.send($0) }
        try #require(try hello.wait() != nil)
        let stopped = Answer<Data?>()
        relay.exchange(Data(#"{"v":1,"id":"stop","op":"quit_for_update","target":{"owner_id":"owner"}}"#.utf8)) {
            stopped.send($0)
        }
        let clean = scenario == .exitFirst || scenario == .eofFirst
        if clean {
            defer {
                // Release both gates even when an observation fails.
                try? gate.write(contentsOf: Data("release\n".utf8))
                drain.signal()
            }
            if scenario == .exitFirst {
                let exit = DispatchSource.makeProcessSource(identifier: try pid.wait(), eventMask: .exit, queue: .global())
                let registered = Answer<Bool>()
                let exited = Answer<Bool>()
                exit.setRegistrationHandler { registered.send(true) }
                exit.setEventHandler { exited.send(true) }
                exit.activate()
                defer { exit.cancel() }
                try #require(try registered.wait())
                try gate.write(contentsOf: Data("exit\n".utf8))
                try #require(try exited.wait())
            } else {
                var descriptor = pollfd(fd: ready.fileDescriptor, events: Int16(POLLIN), revents: 0)
                try #require(poll(&descriptor, 1, 5000) == 1)
            }
            #expect(!stopped.hasReply)
            #expect(throws: BridgeFailure.self) { try ModeLock(mode) }
        }
        if clean {
            #expect(try stopped.wait() == Data(receipt.utf8))
        } else {
            #expect(try stopped.wait() == nil)
            #expect(try lost.wait())
        }
        _ = try ModeLock(mode)
    }
}

extension BridgeTests {
    @Test func widgetViewerScopeIsListenerOwnedAndPreservesDocumentKeys() throws {
        let first = WidgetViewerScope()
        let second = WidgetViewerScope()
        let text = String(repeating: "\\\"", count: 44 * 1024)
        let args = #"{"first_key":"\#(text)","firstKey":"other"}"#
        let action: [String: Any] = ["kind": "widgets", "request": ["action": "call", "args_json": args]]
        let data = try JSONSerialization.data(withJSONObject: ["op": "settings", "v": 1, "id": "one", "action": action])
        #expect(data.count > 128 * 1024 && data.count < Wire.limit)
        func bound(_ scope: WidgetViewerScope) throws -> [String: Any] {
            let bytes = try #require(try scope.bind(data, operation: "settings"))
            let object = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            return try #require(object["action"] as? [String: Any])
        }
        let initial = try bound(first)
        #expect(initial["viewer"] as? String == first.id.uuidString)
        #expect(try bound(second)["viewer"] as? String != first.id.uuidString)
        #expect((initial["request"] as? [String: Any])?["args_json"] as? String == args)
        let spoof = try #require(try first.bind(data, operation: "settings"))
        #expect(throws: BridgeFailure.self) { try second.bind(spoof, operation: "settings") }
        let release = Data(#"{"v":1,"id":"id","op":"release_widget_viewer"}"#.utf8)
        let scoped = try #require(try first.bind(release, operation: "release_widget_viewer"))
        let frame = try #require(try JSONSerialization.jsonObject(with: scoped) as? [String: Any])
        #expect(frame["viewer"] as? String == first.id.uuidString)
        #expect(throws: BridgeFailure.self) { try second.bind(scoped, operation: "release_widget_viewer") }
        let single = Data(#"{"v":1,"id":"hide","op":"release_widget_mount","token":"0123456789abcdef0123456789abcdef"}"#.utf8)
        let boundSingle = try #require(try first.bind(single, operation: "release_widget_mount"))
        let hidden = try #require(try JSONSerialization.jsonObject(with: boundSingle) as? [String: Any])
        #expect(hidden["viewer"] as? String == first.id.uuidString)
        #expect(hidden["token"] as? String == "0123456789abcdef0123456789abcdef")
        #expect(throws: BridgeFailure.self) { try second.bind(boundSingle, operation: "release_widget_mount") }
        let malformed = Data(#"{"v":1,"id":"bad","op":"release_widget_mount"}"#.utf8)
        #expect(throws: BridgeFailure.self) { try first.bind(malformed, operation: "release_widget_mount") }
        let legacy = Data(#"{"v":1,"op":"settings","id":"prefs","action":{"kind":"permissions"}}"#.utf8)
        #expect(try first.bind(legacy, operation: "settings") == nil)
        #expect(try first.bind(Data(), operation: "hello") == nil)
    }

    // Withhold every ordinary reply until the disconnect control arrives.
    // No timer or additional admission slot in the app is needed to release.
    @Test(.serialized, arguments: [false, true])
    func widgetDetachFollowsAcceptedRequestsDespiteBackpressureOrClosing(_ closing: Bool) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        let peer = root.appending(path: "peer")
        let script = #"""
        #!/bin/bash
        set -eu
        read -r -t 8 hello
        echo '{"v":1,"id":"hello","type":"snapshot","snapshot":{"owner_id":"owner"}}'
        while read -r -t 8 frame; do
            printf '%s\n' "$frame" >> received
            case "$frame" in
                *release_widget_viewer*)
                    id=${frame#*'"id":"'}
                    id=${id%%'"'*}
                    printf '{"v":1,"type":"settings","id":"%s","value":null}\n' "$id"
                    exit 0
                    ;;
            esac
        done
        """#
        try script.write(to: peer, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: peer.path)
        let stopped = Answer<Bool>()
        let relay = HostRelay(launch: { HostLaunch(executable: peer, home: root, lease: nil) },
                              changed: { _, _ in }, lost: { stopped.send(true) })
        let listener = NSXPCListener.anonymous()
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        defer { connection.invalidate(); listener.invalidate() }
        let viewer = Viewer(connection: connection, relay: relay, fingerprint: "test")
        viewer.identify("test") { _ in }
        let hello = Answer<Data?>()
        viewer.exchange(Data(#"{"v":1,"id":"hello","op":"hello"}"#.utf8)) { hello.send($0) }
        #expect(try hello.wait() != nil)
        let mount = Data(#"{"v":1,"id":"mount","op":"settings","action":{"kind":"widgets","request":{"action":"mount"}}}"#.utf8)
        viewer.exchange(mount) { _ in }
        if closing {
            relay.exchange(Data(#"{"v":1,"id":"quit","op":"quit","target":{"owner_id":"owner"}}"#.utf8)) { _ in }
        } else {
            for i in 1..<32 {
                relay.exchange(Data(#"{"v":1,"id":"pending-\#(i)","op":"health"}"#.utf8)) { _ in }
            }
            let full = Answer<Data?>()
            relay.exchange(Data(#"{"v":1,"id":"excess","op":"health"}"#.utf8)) { full.send($0) }
            let rejected = try #require(try full.wait())
            #expect(try Wire.decode(rejected, request: false).type == "error")
        }
        let released = Answer<Bool>()
        viewer.detach { released.send(true) }
        let reidentify = Answer<Bool>()
        viewer.identify("test") { reidentify.send($0) }
        #expect(try reidentify.wait() == false)
        let late = Answer<Data?>()
        viewer.exchange(mount) { late.send($0) }
        #expect(try late.wait() == nil)
        #expect(try released.wait())
        #expect(try stopped.wait())
        let lines = try String(contentsOf: root.appending(path: "received"), encoding: .utf8).split(separator: "\n")
        #expect(lines.count == (closing ? 3 : 33))
        let frames = try lines.map { line in
            try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
        let scope = try #require((frames.first?["action"] as? [String: Any])?["viewer"] as? String)
        #expect(frames.last?["op"] as? String == "release_widget_viewer")
        #expect(frames.last?["viewer"] as? String == scope)
    }
}
