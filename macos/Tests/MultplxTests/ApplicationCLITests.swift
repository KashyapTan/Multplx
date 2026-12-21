import CryptoKit
import Darwin
import Foundation
import HostBridge
import Testing
@testable import Multplx

private actor ApplicationCLIPeer: NativeHostTransport {
    var count = 0
    private var ids: Set<String> = []
    private let failure: String?
    init(failure: String? = nil) { self.failure = failure }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let object = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let op = try #require(object["op"] as? String)
        if op == "hello" || op == "snapshot" {
            struct Frame: Encodable {
                let v = 1
                let id: String
                let type = "snapshot"
                let snapshot = AgentFixture.snapshot()
            }
            return try JSONEncoder().encode(Frame(id: id))
        }
        #expect(op == "settings")
        let payload = try JSONDecoder().decode(NativeTargetPayload.self, from: request)
        #expect(payload.target == AgentFixture.target("main"))
        let settings = try #require(object["action"] as? [String: Any])
        #expect(settings["kind"] as? String == "application")
        let external = try #require(settings["request"] as? [String: Any])
        #expect(external["action"] as? String == "external")
        let inner = try #require(external["request"] as? [String: Any])
        count += 1
        let inserted = ids.insert(id).inserted
        #expect(inserted)
        if count == 1, let failure {
            try await Task.sleep(for: .milliseconds(20))
            if failure == "timeout" { throw NativeHostError.timedOut }
            return Data(#"{"v":1,"id":"\#(id)","type":"error","code":"\#(failure)","message":"private detail"}"#.utf8)
        }
        if inner["action"] as? String == "read" {
            return Data(#"{"v":1,"id":"\#(id)","type":"settings","value":{"revision":1},"private":"redacted"}"#.utf8)
        }
        return Data(#"{"v":1,"id":"\#(id)","type":"receipt","cursor":1,"status":"saved","message":"Approval requested"}"#.utf8)
    }
}

struct ApplicationCLITests {
    private let code = "0123456789abcdef0123456789abcdef"

    @Test func pairedInspectionsUseDirectReadDeadlinesOnlyForKnownOperations() throws {
        for ordinary: TimeInterval in [15, 20] {
            for (operation, deadline) in [
                ("mcp", 90.0), ("mcp_page", 90), ("library_scan", 90), ("library_list", 90),
                ("native_page", 90), ("library_preview_local", 90), ("library_preview_edit_local", 90),
                ("detect_provider", 120), ("models", ordinary), ("skills", ordinary)
            ] {
                let input = Data(#"{"action":"inspect","operation":"\#(operation)","arguments":{"provider":"codex"}}"#.utf8)
                let payload = try ApplicationCLIBridge.payload(input, target: AgentFixture.target("main"))
                let bytes = try NativeRequest(id: "test", operation: "settings", payload: payload).bytes()
                let policy = HostOperation(nil, ordinary: ordinary, request: bytes)
                #expect(policy.name == "settings." + operation)
                #expect(policy.deadline == deadline && policy.readOnly)
                #expect(policy.provider == nil)
            }
        }
        for input in [
            #"{"action":"invoke","operation":"mcp"}"#,
            #"{"action":"inspect","operation":"library_auth"}"#,
            #"{"action":"set","values":{"operation":"detect_provider"}}"#
        ] {
            let payload = try ApplicationCLIBridge.payload(Data(input.utf8), target: AgentFixture.target("main"))
            let bytes = try NativeRequest(id: "test", operation: "settings", payload: payload).bytes()
            let policy = HostOperation("settings", ordinary: 15, request: bytes)
            #expect(policy.name == "settings.application")
            #expect(policy.deadline == 15 && !policy.readOnly)
        }
    }

    @MainActor @Test func inspectionFailuresStayLocalToOnePairedTurn() async throws {
        for failure in ["timeout", "inspection_timeout", "busy", "overloaded"] {
            let peer = ApplicationCLIPeer(failure: failure)
            let host = NativeHostStore(home: AgentFixture.home, transport: peer)
            await host.refresh()
            let target = try #require(ExtensionSettings.current(host))
            let inspect = Data(#"{"action":"inspect","operation":"mcp"}"#.utf8)
            let result = try await ApplicationCLIBridge.respond(inspect, host: host, target: target)
            let message = failure.contains("timeout") ? "Inspection timed out. Try again later."
                                                      : "Inspection is busy. Try again shortly."
            #expect(try JSONDecoder().decode(ApplicationValues.self, from: result) == ["error": .string(message)])
            #expect(host.isReady)
            let read = Data(#"{"action":"read"}"#.utf8)
            let next = try await ApplicationCLIBridge.respond(read, host: host, target: target)
            #expect(try JSONDecoder().decode(ApplicationValues.self, from: next) == ["revision": .integer(1)])
            #expect(await peer.count == 2)
        }
    }

    @MainActor @Test func uncertainProposalIsNeverReplayedOrReportedAsAnInspection() async throws {
        let peer = ApplicationCLIPeer(failure: "timeout")
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        await host.refresh()
        let target = try #require(ExtensionSettings.current(host))
        let proposal = Data(#"{"action":"set","values":{"appearance.theme":"black"},"revision":1}"#.utf8)
        await #expect(throws: NativeHostError.self) {
            try await ApplicationCLIBridge.respond(proposal, host: host, target: target)
        }
        #expect(await peer.count == 1)
    }

    @Test func rejectsMalformedCodeAndUnavailablePeer() async throws {
        #expect(!ApplicationCLIConnection.valid("../" + code))
        #expect(!ApplicationCLIConnection.valid(String(repeating: "ü", count: 16)))
        #expect(ApplicationCLIConnection.valid(code))
        let connection = try ApplicationCLIConnection(code: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
        await #expect(throws: (any Error).self) { try await connection.open() }
        connection.cancel()
    }

    @Test func rustFramingAuthenticatesKeySequenceAndChallenge() throws {
        // Same binary vector exercised by the Rust CLI.
        let sealed = try #require(Data(base64Encoded: "AAAAAAAAAAAAAAAApiUko8DHTxxGYp8CupHBVVc9cgju+bXb0vcVaBcWvQ77"))
        var app = ApplicationCLIConnection.Codec(code: code)
        app.binding = Data(repeating: 0, count: 16)
        let read = try app.open(sealed)
        #expect(read == Data(#"{"action":"read"}"#.utf8))
        #expect(throws: (any Error).self) { try app.open(sealed) }
        var wrong = ApplicationCLIConnection.Codec(code: String(repeating: "a", count: 32))
        wrong.binding = app.binding
        #expect(throws: (any Error).self) { try wrong.open(sealed) }
        var stale = ApplicationCLIConnection.Codec(code: code)
        stale.binding = Data(repeating: 1, count: 16)
        #expect(throws: (any Error).self) { try stale.open(sealed) }
        var peer = ApplicationCLIConnection.Codec(code: code)
        peer.binding = app.binding
        _ = try peer.open(sealed)
        _ = try? peer.open(sealed)
        let response = try app.seal(read)
        #expect(response.prefix(4).reduce(0) { ($0 << 8) | Int($1) } == response.count - 4)
        let opened = try peer.open(Data(response.dropFirst(4)))
        #expect(opened == read)
    }

    @MainActor @Test func settingsRouteBoundToLiveMainWithNoControlActions() async throws {
        let peer = ApplicationCLIPeer()
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        await host.refresh()
        let target = try #require(ExtensionSettings.current(host))
        let read = Data(#"{"action":"read"}"#.utf8)
        let result = try await ApplicationCLIBridge.respond(read, host: host, target: target)
        #expect(try JSONDecoder().decode(ApplicationValues.self, from: result) == ["revision": .integer(1)])
        let proposal = Data(#"{"action":"set","values":{"appearance.theme":"black"},"revision":1}"#.utf8)
        let pending = try await ApplicationCLIBridge.respond(proposal, host: host, target: target)
        #expect(try JSONDecoder().decode(ApplicationValues.self, from: pending)["status"] == .string("pending"))
        for name in ["register", "external", "decide"] {
            let payload = Data(#"{"action":"\#(name)"}"#.utf8)
            #expect(throws: (any Error).self) { try ApplicationCLIBridge.payload(payload, target: target) }
        }
        await #expect(throws: NativeHostError.stale) {
            try await ApplicationCLIBridge.respond(read, host: host, target: AgentFixture.target("main", revision: 7))
        }
        #expect(await peer.count == 2)
    }
}

extension ApplicationCLITests {
    @Test func localPeerHandshakeAndDisconnect() async throws {
        // Exercise the actual same-user Darwin socket and CryptoKit framing.
        let ticket = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let digest = SHA256.hash(data: Data(ticket.utf8)).map { String(format: "%02x", $0) }.joined()
        let folder = "/tmp/mx-app-" + digest
        let path = folder + "/pair"
        try #require(mkdir(folder, 0o700) == 0)
        defer { unlink(path); rmdir(folder) }
        let listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(listener >= 0)
        defer { Darwin.close(listener) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(result == 0)
        try #require(listen(listener, 1) == 0)
        let app = try ApplicationCLIConnection(code: ticket)
        defer { app.cancel() }
        let open = Task.detached { try await app.open() }
        var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        try #require(poll(&ready, 1, 5_000) == 1)
        let socket = Darwin.accept(listener, nil, nil)
        try #require(socket >= 0)
        let peer = FileHandle(fileDescriptor: socket, closeOnDealloc: true)
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        try #require(setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0)
        func readFrame(_ count: Int) throws -> Data {
            var frame = Data(count: count)
            let size = frame.withUnsafeMutableBytes { bytes -> Int in
                guard let buffer = bytes.baseAddress else { return -1 }
                return Darwin.recv(socket, buffer, count, MSG_WAITALL)
            }
            try #require(size == count)
            return Data(frame.dropFirst(4))
        }
        var codec = ApplicationCLIConnection.Codec(code: ticket)
        codec.binding = Data(repeating: 1, count: 16)
        try peer.write(contentsOf: codec.binding)
        let challenge = try codec.open(readFrame(48))
        #expect(challenge.count == 16)
        codec.binding.append(challenge)
        try peer.write(contentsOf: codec.seal(Data("mx.app.v1".utf8)))
        try await open.value
        let read = Data(#"{"action":"read"}"#.utf8)
        try peer.write(contentsOf: codec.seal(read))
        let request = try await app.request()
        #expect(request == read)
        try await app.respond(Data("{}".utf8))
        let value = try codec.open(readFrame(34))
        #expect(value == Data("{}".utf8))
        app.cancel()
        await #expect(throws: (any Error).self) { try await app.request() }
    }
}
