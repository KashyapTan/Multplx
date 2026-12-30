import Foundation
import Testing
@testable import Multplx

@Suite(.serialized) @MainActor
struct ExtensionSettingsTests {}

/// Drive the production store and JSON codecs without launching a real provider.
actor ExtensionSettingsPeer: NativeHostTransport {
    enum Response: Sendable {
        case catalog(String), saved, uncertain, rejected, lost
        case heldStale(AsyncStream<Void>.Continuation, AsyncStream<Void>)
        case heldDiscovery(AsyncStream<Void>.Continuation, AsyncStream<Void>)
    }

    private var replies: [Response]
    private var beforeReply: (@MainActor @Sendable () async -> Void)?

    /// Interleave one action after preparing an answer, without delaying snapshots.
    func beforeNextSettingsReply(_ action: @escaping @MainActor @Sendable () async -> Void) {
        beforeReply = action
    }

    private(set) var kinds: [String] = []
    private(set) var calls: [Data] = []
    private var turn = "t1"
    private var workerRole = "worker"

    func changeRole(_ role: String) {
        workerRole = role
        cursor += 1
    }
    private var cursor = 0
    private var readOnly = false
    private var ids = Set<String>()

    private var applicationRevision: UInt64?
    private var nativeRevision: UInt64?
    private var discoveryAccount: String?
    private var connecting = false

    func inventoryChanged(application: UInt64? = nil, native: UInt64? = nil) {
        if let application { applicationRevision = application }
        if let native { nativeRevision = native }
        cursor += 1
    }

    init(_ replies: [Response], discoveryAccount: String? = nil) {
        self.replies = replies
        self.discoveryAccount = discoveryAccount
    }

    @MainActor func connect() async -> NativeHostStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let host = NativeHostStore(home: root, transport: self)
        await host.refresh()
        return host
    }

    func switchAccount(_ account: String?) {
        connecting = account == nil
        discoveryAccount = account
        cursor += 1
    }

    func advance(readOnly: Bool = false) {
        turn = "t2"
        self.readOnly = readOnly
        cursor += 1
    }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let frame = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        #expect(frame["v"] as? Int == 1)
        #expect(frame["id"] as? String == id)
        #expect(ids.insert(id).inserted)
        let op = try #require(frame["op"] as? String)
        var target: [String: Any] = [
            "home_id": "root", "owner_id": "owner", "epoch": 2, "task_id": "main", "conversation_id": "main",
            "attempt_id": "a", "generation": 3, "revision": 4, "execution_id": "e", "session_id": "s", "turn_id": turn
        ]
        var response: [String: Any] = ["v": 1, "id": id]
        if op == "hello" || op == "snapshot" {
            let main: [String: Any] = ["name": "Root", "provider": "codex", "role": "orchestrator",
                                        "state": "busy", "target": target]
            target["task_id"] = "worker"
            target["conversation_id"] = "child"
            target["home_id"] = "child-home"
            let worker: [String: Any] = ["name": "Worker", "provider": "codex", "role": workerRole,
                                          "state": "busy", "target": target]
            let providers = connecting ? [["id": "codex", "state": "connecting"]] : discoveryAccount.map {
                [["id": "codex", "state": "connected", "account": $0]]
            } ?? []
            response["type"] = "snapshot"
            var snapshot: [String: Any] = ["owner_id": "owner", "home_id": "root", "cursor": cursor, "service": "foreground",
                                    "read_only": readOnly, "observed_at_ms": 123, "agents": [worker, main], "providers": providers]
            snapshot["application_revision"] = applicationRevision
            snapshot["native_revision"] = nativeRevision
            response["snapshot"] = snapshot
        } else {
            try #require(op == "settings" || (op == "refresh_usage" && discoveryAccount != nil))
            try #require(!readOnly)
            let recipient = try #require(frame["target"] as? NSDictionary)
            try #require(recipient.isEqual(to: target))
            let kind: String
            if op == "refresh_usage" {
                #expect(frame["provider"] as? String == "codex")
                #expect(frame["account"] as? String == discoveryAccount)
                #expect(frame["discovery"] as? Bool == true)
                kind = "discovery"
            } else {
                let action = try #require(frame["action"] as? [String: Any])
                kind = try #require(action["kind"] as? String)
            }
            kinds.append(kind)
            calls.append(request)
            try #require(!replies.isEmpty)
            let reply = replies.removeFirst()
            switch reply {
            case .catalog(let json):
                #expect(["mcp", "mcp_page", "mcp_refresh", "read_mcp", "review_mcp",
                         "library_read_local", "library_preview_edit_local",
                         "skills", "view_skill", "review_skill", "library_scan", "library_auth",
                         "library_environment", "library_forget_environment",
                         "library_preview_local", "library_list", "native_page", "native_progress"].contains(kind))
                response["type"] = "settings"
                response["value"] = try JSONSerialization.jsonObject(with: Data(json.utf8))
            case .heldStale(let began, let resume):
                began.yield()
                began.finish()
                for await _ in resume { break }
                response["type"] = "error"
                response["code"] = "stale_target"
                response["message"] = "Tool availability changed."
                response["retryable"] = true
            case .heldDiscovery(let began, let resume):
                began.yield()
                began.finish()
                for await _ in resume { break }
                cursor += 1
                response["type"] = "receipt"
                response["cursor"] = cursor
                response["message"] = "Fixture"
                response["status"] = "saved"
            case .saved, .uncertain:
                cursor += 1
                response["type"] = "receipt"
                response["cursor"] = cursor
                response["message"] = "Fixture"
                if case .saved = reply { response["status"] = "saved" }
                else { response["status"] = "uncertain" }
            case .rejected:
                response["type"] = "error"
                response["code"] = "invalid_state"
                response["message"] = "Missing SKILL.md"
                response["retryable"] = false
            case .lost:
                throw NativeHostError(code: "disconnected", message: "/private/fixture-secret")
            }
            if op == "settings", let action = beforeReply {
                beforeReply = nil
                await action()
            }
        }
        return try JSONSerialization.data(withJSONObject: response)
    }
}

func extensionAction(_ data: Data) throws -> [String: Any] {
    let request = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    return try #require(request["action"] as? [String: Any])
}
