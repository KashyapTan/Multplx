import SwiftUI
import Testing
@testable import Multplx

/// The old conversation can itself only read, even when new workers have
/// broader permissions. Record exactly which saves include an explicit pin.
private actor LegacyAccessPeer: NativeHostTransport {
    enum Fault { case none, ignorePin, loseLimit, broadenWorkers }
    private let fault: Fault
    private var workspace: String
    private var limit: String
    private var model = "compact"
    private var effort: String? = "low"
    private var revision = 1
    private(set) var pins = [Bool?]()

    init(workspace: String = "full_access", limit: String = "full_access", fault: Fault = .none) {
        self.workspace = workspace
        self.limit = limit
        self.fault = fault
    }

    func changeDefault(_ mode: String) { workspace = mode }

    func exchange(_ data: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let request = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let op = try #require(request["op"] as? String)
        let target: [String: Any] = ["home_id": "home", "owner_id": "owner", "epoch": 1, "task_id": "main",
                                     "conversation_id": "main", "revision": 1, "attempt_id": "a", "generation": 1,
                                     "execution_id": "initial", "session_id": "prior"]
        if op == "hello" || op == "snapshot" {
            let scoped = workspace == "full_access" || limit == "read_only" ? limit : workspace
            let effective = (revision > 1 && fault == .broadenWorkers) ? "full_access" : scoped
            var preferences: [String: Any] = ["model": model, "permission": "read_only", "editable": true,
                "permissions": ["read_only", "full_access"], "revision": revision,
                "worker_permission": effective, "worker_permission_limit": limit]
            preferences["effort"] = effort
            let main: [String: Any] = ["target": target, "name": "Root", "state": "idle", "provider": "codex",
                                       "role": "orchestrator", "preferences": preferences]
            let provider: [String: Any] = ["id": "codex", "state": "connected", "version": "fixture", "account": "fixture",
                                           "models": ["compact", "other"], "efforts": ["compact": ["low", "high"]]]
            let snapshot: [String: Any] = ["home_id": "home", "owner_id": "owner", "cursor": revision,
                "agents": [main], "providers": [provider], "observed_at_ms": 1, "service": "foreground", "read_only": false]
            return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "snapshot", "id": id, "snapshot": snapshot])
        }
        try #require(op == "set_preferences")
        let supplied = try #require(request["target"] as? NSDictionary)
        #expect(supplied.isEqual(to: target))
        #expect(request["account"] as? String == "fixture")
        #expect(request["permission"] as? String == "read_only")
        #expect(request["revision"] as? Int == revision)
        model = try #require(request["model"] as? String)
        effort = request["effort"] as? String
        let pin = request["pin_read_only"] as? Bool
        pins.append(pin)
        if pin == true && fault != .ignorePin { limit = "read_only" }
        if fault == .loseLimit { limit = "full_access" }
        revision += 1
        return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "receipt", "id": id, "cursor": revision,
                                                          "message": "Saved", "status": "saved"])
    }
}

@Suite(.serialized) @MainActor
struct LegacyPermissionTests {
    private func connect(_ peer: LegacyAccessPeer) async -> NativeHostStore {
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        return host
    }

    private func review(_ host: NativeHostStore) throws -> AgentSettings {
        let snapshot = try #require(host.snapshot)
        return AgentSettings(agent: try #require(snapshot.main), snapshot: snapshot)
    }

    @Test func choosingReadOnlyAgainSetsALastingLimitEvenUnderAReadOnlyDefault() async throws {
        let peer = LegacyAccessPeer(workspace: "read_only")
        let host = await connect(peer)
        let agent = try review(host)
        let choice = try #require(agent.choice)
        var draft = ChatPermissionDraft(agent)
        #expect(draft.permission == .readOnly)
        #expect(draft.workerSummary == "New workers · Read only (workspace default)")
        #expect(draft.canLimitWorkers)
        draft.select(.readOnly)
        #expect(draft.pinReadOnly)
        #expect(draft.workerSummary?.contains("Save") == true)
        #expect(await peer.pins.isEmpty)
        try await agent.save(choice, permission: .readOnly, allowEditing: false, pinReadOnly: draft.pinReadOnly, host: host)
        #expect(await peer.pins == [true])
        await peer.changeDefault("full_access")
        await host.refresh()
        let reopened = ChatPermissionDraft(try review(host))
        #expect(reopened.workerSummary == "New workers · Read only (chat limit)")
        #expect(!reopened.canLimitWorkers)
        #expect(!reopened.pinReadOnly)
    }

    @Test func passiveSavesPreserveBothLegacyAndExplicitLimits() async throws {
        for limit in ["full_access", "workspace_edit", "read_only"] {
            let peer = LegacyAccessPeer(workspace: "read_only", limit: limit)
            let host = await connect(peer)
            for choice in [ModelChoice(harness: .codex, model: "compact", effort: "high"),
                           ModelChoice(harness: .codex, model: "other")] {
                let agent = try review(host)
                let draft = ChatPermissionDraft(agent)
                try await agent.save(choice, permission: .readOnly, allowEditing: false, pinReadOnly: draft.pinReadOnly, host: host)
                #expect(try review(host).workerAccess?.limit.rawValue == limit)
            }
            #expect(await peer.pins == [nil, nil])
        }
    }

    @Test func changedWorkerAccessRequiresAReopenedEditor() async throws {
        let peer = LegacyAccessPeer(limit: "workspace_edit")
        let host = await connect(peer)
        let agent = try review(host)
        let choice = try #require(agent.choice)
        #expect(ChatPermissionDraft(agent).workerSummary == "New workers · Workspace edit (chat limit)")
        await peer.changeDefault("read_only")
        await host.refresh()
        let current = try review(host)
        #expect(ChatPermissionDraft(current).workerSummary == "New workers · Read only (workspace default). Chat limit · Workspace edit")
        #expect(agent.preferences?.revision == current.preferences?.revision)
        await #expect(throws: NativeHostError.stale) {
            try await agent.save(choice, permission: .readOnly, allowEditing: false, pinReadOnly: true, host: host)
        }
        #expect(await peer.pins.isEmpty)
    }

    @Test func receiptsCannotConcealMissingOrBroadenedWorkerLimits() async throws {
        for fault in [LegacyAccessPeer.Fault.ignorePin, .broadenWorkers, .loseLimit] {
            let passive = fault == .loseLimit
            let peer = LegacyAccessPeer(workspace: "read_only", limit: passive ? "read_only" : "full_access", fault: fault)
            let host = await connect(peer)
            let agent = try review(host)
            let choice = try #require(agent.choice)
            do {
                try await agent.save(choice, permission: .readOnly, allowEditing: false, pinReadOnly: !passive, host: host)
                Issue.record("The saved permission was never confirmed")
            } catch {
                #expect((error as? NativeHostError)?.code == "unconfirmed")
            }
        }
    }

    @Test func changingSelectionClearsPinAndStillRequiresBroaderPermissionConfirmation() async throws {
        let peer = LegacyAccessPeer()
        let host = await connect(peer)
        let agent = try review(host)
        let choice = try #require(agent.choice)
        var draft = ChatPermissionDraft(agent)
        draft.select(.readOnly)
        draft.select(.fullAccess)
        #expect(!draft.pinReadOnly)
        await #expect(throws: NativeHostError.stale) {
            try await agent.save(choice, permission: .fullAccess, allowEditing: false, pinReadOnly: draft.pinReadOnly, host: host)
        }
        #expect(await peer.pins.isEmpty)
    }

    /// Exercise the real SwiftUI actions in a detached view, without opening a
    /// window or sending accessibility events to another process.
    @Test func limitingWorkersRequiresSaveAndIsVisibleOnReopening() async throws {
        let peer = LegacyAccessPeer()
        let host = await connect(peer)
        var saves = 0
        func openEditor() throws -> NSView {
            let agent = try review(host)
            let editor = ModelEditor(role: .current, host: host, target: agent.id, defaults: .init(), review: agent) { _ in
                saves += 1
            }
            let root = NSHostingView(rootView: editor.environment(\.accessibilityEnabled, true))
            root.frame = CGRect(origin: .zero, size: root.fittingSize)
            return root
        }
        func control(_ id: String, in root: NSView) -> AnyObject? {
            func find(_ nodes: [Any]) -> AnyObject? {
                for case let node as AnyObject in nodes {
                    if node.accessibilityIdentifier?() == id { return node }
                    if let child = find(node.accessibilityChildren?() ?? []) { return child }
                }
                return nil
            }
            root.layoutSubtreeIfNeeded()
            return find(root.accessibilityChildrenInNavigationOrder() ?? [])
        }
        func summary(_ root: NSView) -> String? {
            (control("models-worker-access", in: root)?.accessibilityValue?() as Any?) as? String
        }
        for action in ["models-cancel", "models-save"] {
            let root = try openEditor()
            #expect(summary(root) == "New workers · Full access (workspace default)")
            try #require(control("models-limit-workers", in: root)?.accessibilityPerformPress?() == true)
            let pending = ContinuousClock.now + .seconds(3)
            while summary(root)?.contains("Save") != true && ContinuousClock.now < pending {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(summary(root)?.contains("Save") == true)
            #expect(await peer.pins.isEmpty)
            try #require(control(action, in: root)?.accessibilityPerformPress?() == true)
            if action == "models-save" {
                let deadline = ContinuousClock.now + .seconds(3)
                while saves == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            } else {
                await Task.yield()
                #expect(saves == 0)
                #expect(await peer.pins.isEmpty)
            }
        }
        #expect(saves == 1)
        #expect(await peer.pins == [true])
        let reopened = try openEditor()
        #expect(summary(reopened) == "New workers · Read only (chat limit)")
        #expect(control("models-limit-workers", in: reopened) == nil)
    }
}
