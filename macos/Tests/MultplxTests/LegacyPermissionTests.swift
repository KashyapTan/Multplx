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

    /// Exercise the real scrollable sheet and its native discard prompt in
    /// the same isolated host used for the other Settings interactions.
    @Test func limitingWorkersRequiresSaveAndIsVisibleOnReopening() async throws {
        let peer = LegacyAccessPeer()
        let host = await connect(peer)
        var saves = 0
        func openEditor() throws -> HostedView<some View> {
            let agent = try review(host)
            let editor = ModelEditor(role: .current, host: host, target: agent.id, defaults: .init(), review: agent) { _ in
                saves += 1
            }
            return HostedView(editor.environment(\.accessibilityEnabled, true), width: 480, height: 560)
        }
        func control(_ id: String, in view: HostedView<some View>) -> HostedWidgetElement? {
            view.widgetElements(scanVisibleContent: true).first { $0.id == id }
        }
        func summary(_ view: HostedView<some View>) -> String? {
            control("models-worker-access", in: view)?.value
        }
        func revealPermissions(_ view: HostedView<some View>) async throws {
            try await view.wait(for: "model editor document") {
                view.views(NSScrollView.self).first?.documentView?.bounds.isEmpty == false
            }
            let document = try #require(view.views(NSScrollView.self).first?.documentView)
            let bottom = document.isFlipped ? document.bounds.maxY - 1 : document.bounds.minY
            document.scrollToVisible(CGRect(x: 0, y: bottom, width: 1, height: 1))
            try await view.wait(for: "worker access summary") { summary(view) != nil }
        }
        for action in ["models-cancel", "models-save"] {
            let root = try openEditor()
            defer { root.close() }
            try await revealPermissions(root)
            #expect(summary(root) == "New workers · Full access (workspace default)")
            try #require(control("models-limit-workers", in: root)).press()
            try await root.wait(for: "unsaved worker limit") { summary(root)?.contains("Save") == true }
            #expect(await peer.pins.isEmpty)
            try #require(control(action, in: root)).press()
            if action == "models-save" {
                try await root.wait(for: "saved worker limit") { saves == 1 }
            } else {
                try await root.wait(for: "discard confirmation") { root.window.attachedSheet?.contentView != nil }
                let sheet = try #require(root.window.attachedSheet)
                sheet.ignoresMouseEvents = true
                sheet.alphaValue = 0
                func discard(_ node: NSView) -> NSButton? {
                    if let button = node as? NSButton, button.title == "Discard changes" { return button }
                    for child in node.subviews {
                        if let button = discard(child) { return button }
                    }
                    return nil
                }
                let content = try #require(sheet.contentView)
                try #require(discard(content)).performClick(nil)
                try await root.wait(for: "discarded worker limit") { root.window.attachedSheet == nil }
                #expect(saves == 0)
                #expect(await peer.pins.isEmpty)
            }
        }
        #expect(saves == 1)
        #expect(await peer.pins == [true])
        let reopened = try openEditor()
        defer { reopened.close() }
        try await revealPermissions(reopened)
        #expect(summary(reopened) == "New workers · Read only (chat limit)")
        #expect(control("models-limit-workers", in: reopened) == nil)
    }
}
