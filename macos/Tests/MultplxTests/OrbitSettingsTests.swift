import SwiftUI
import Testing
@testable import Multplx

/// Hold an actual permission read open until the hosted controls have been inspected.
@MainActor private final class PermissionReadGate {
    private let gate = AsyncStream<Void>.makeStream()
    private(set) var waiting = false

    func wait() async {
        waiting = true
        for await _ in gate.stream { break }
    }

    func release() { gate.continuation.finish() }
}

/// Two chats share a provider. The original main is restricted, the new main
/// can choose Full access and only the worker can choose Workspace edit.
private actor AgentPreferencePeer: NativeHostTransport {
    enum Fault {
        case none, switchedAccount, staleTarget, removedModel, removedEffort, unchanged, denied
        case usageSample, usageDenied, removedEffortAfterSave
    }
    private var fault: Fault = .none
    private var cursor = 1
    private var model = "reviewed"
    private var effort: String? = "high"
    private var permission = "read_only"
    private var revision = 4
    private var defaultPermission = "full_access"
    private var permissionReadGate: PermissionReadGate?
    private(set) var reads = 0
    private var newMain = false
    private var retained: String?
    private var canReduce = false

    func pauseLaunch(_ id: String, canReduce: Bool) {
        permission = "full_access"
        retained = id
        self.canReduce = canReduce
        cursor += 1
    }

    func useNewMain() { newMain = true; cursor += 1 }
    private(set) var writes = 0

    func holdPermissionRead(until gate: PermissionReadGate) { permissionReadGate = gate }
    func changeDefault(_ value: String) { defaultPermission = value }
    func simulate(_ value: Fault) { fault = value; cursor += 1 }

    func exchange(_ data: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let request = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let op = try #require(request["op"] as? String)
        func target(_ name: String) -> [String: Any] {
            ["home_id": "home", "owner_id": "owner", "epoch": 1, "task_id": name, "conversation_id": name,
             "attempt_id": "attempt", "generation": 3, "revision": fault == .staleTarget && name == "worker" ? 2 : 1,
             "execution_id": "execution"]
        }
        func frame(_ kind: String, _ fields: [String: Any]) throws -> Data {
            var result = fields
            result["id"] = id
            result["v"] = 1
            result["type"] = kind
            return try JSONSerialization.data(withJSONObject: result)
        }
        if ["hello", "snapshot"].contains(op) {
            func agent(_ name: String) -> [String: Any] {
                let root = name == "main"
                var values: [String: Any] = [
                    "model": root ? "original" : model, "permission": root ? "read_only" : permission,
                    "permissions": root ? ["read_only"] : ["read_only", "workspace_edit", "full_access"],
                    "editable": true, "revision": root ? 1 : revision
                ]
                if root && newMain {
                    values["permission"] = "full_access"
                    values["permissions"] = ["read_only", "full_access"]
                }
                if !root { values["effort"] = effort }
                var result: [String: Any] = ["target": target(name), "name": root ? "Root" : "Importer", "provider": "codex",
                                             "role": root ? "orchestrator" : "implementer", "state": "idle"]
                if !root, let retained {
                    result["state"] = "failed"
                    result["paused"] = true
                    result["queue"] = [["id": retained, "text": "Waiting", "held": false] as [String: Any]]
                    values["editable"] = false
                    values["can_reduce_access"] = canReduce && permission == "full_access"
                }
                result["preferences"] = values
                return result
            }
            let lostEffort = fault == .removedEffort || (fault == .removedEffortAfterSave && writes > 0)
            var provider: [String: Any] = [
                "id": "codex", "state": "connected", "account": fault == .switchedAccount ? "different" : "binding",
                "account_display": "te…@ex… · Dept… · plus", "version": "fixture",
                "models": fault == .removedModel ? ["original"] : ["original", "reviewed"],
                "efforts": ["original": ["low"], "reviewed": lostEffort ? ["low"] : ["low", "high"]]
            ]
            if fault == .usageSample || fault == .usageDenied {
                provider["verified_at_ms"] = 30_000
                provider["usage"] = ["observed_at_ms": 30_000, "allowed": fault == .usageSample, "primary": 20] as [String: Any]
            }
            let snapshot: [String: Any] = ["owner_id": "owner", "home_id": "home", "cursor": cursor,
                                           "observed_at_ms": 10, "service": "foreground", "read_only": false,
                                           "agents": [agent("main"), agent("worker")], "providers": [provider]]
            return try frame("snapshot", ["snapshot": snapshot])
        }
        if op == "update" {
            let action = try #require(request["action"] as? [String: String])
            try #require(action == ["kind": "status"])
            return try frame("update", ["value": ["components": []]])
        }
        if op == "settings" {
            let action = try #require(request["action"] as? [String: String])
            let supplied = try #require(request["target"] as? NSDictionary)
            #expect(supplied.isEqual(to: target("main")))
            if action == ["kind": "permissions"] {
                reads += 1
                if let gate = permissionReadGate {
                    permissionReadGate = nil
                    await gate.wait()
                }
                return try frame("settings", ["value": ["permission": defaultPermission]])
            }
            try #require(action["kind"] == "save_permissions")
            writes += 1
            guard action["expected"] == defaultPermission else {
                return try frame("error", ["code": "conflict", "message": "Default changed"])
            }
            if fault != .unchanged { defaultPermission = try #require(action["permission"]) }
            cursor += 1
            return try frame("receipt", ["cursor": cursor, "status": "saved", "message": "Saved"])
        }
        writes += 1
        try #require(op == "set_preferences")
        let supplied = try #require(request["target"] as? NSDictionary)
        #expect(supplied.isEqual(to: target("worker")))
        #expect(request["account"] as? String == "binding")
        #expect(request["provider"] as? String == "codex")
        #expect(request["revision"] as? Int == revision)
        if fault == .denied {
            return try frame("error", ["code": "stale_target", "message": "private-binding"])
        }
        if fault != .unchanged {
            model = try #require(request["model"] as? String)
            permission = try #require(request["permission"] as? String)
            effort = request["effort"] as? String
            revision += 1
        }
        cursor += 1
        return try frame("receipt", ["cursor": cursor, "status": "saved", "message": "Saved"])
    }
}

@Suite(.serialized) @MainActor
struct OrbitSettingsTests {
    private func fixture() async throws -> (AgentPreferencePeer, NativeHostStore, AgentSettings) {
        let peer = AgentPreferencePeer()
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        let snapshot = try #require(host.snapshot)
        let worker = try #require(snapshot.agents.first { $0.id == "worker" })
        return (peer, host, AgentSettings(agent: worker, snapshot: snapshot))
    }

    @Test func workerFollowUpsNeverInheritSteerOrLeakTaskNames() async throws {
        let (_, host, worker) = try await fixture()
        let main = try #require(host.snapshot?.main?.target)
        let suite = "ScopedFollowUp.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = BusyFollowUp.preferenceKey(for: worker.id)
        #expect(!key.contains("worker"))
        defaults.set("steer", forKey: "busyFollowUp")
        #expect(BusyFollowUp.mode(for: main, defaults: defaults) == "steer")
        #expect(BusyFollowUp.mode(for: worker.id, defaults: defaults) == "queue")
        let view = HostedView(FollowUpSetting(target: worker.id, queuesInsteadOfSteering: true)
            .defaultAppStorage(defaults).environment(\.accessibilityEnabled, true))
        func showsQueueFallback() -> Bool {
            view.widgetElements().contains { $0.id == "settings-busy-queue-fallback" }
        }
        defer { view.close() }
        view.window.displayIfNeeded()
        await Task.yield()
        #expect(!showsQueueFallback())
        try view.click(CGPoint(x: view.host.bounds.maxX - 43, y: view.host.bounds.midY))
        try await view.wait(for: "scoped Steer") { defaults.string(forKey: key) == "steer" && showsQueueFallback() }
        defaults.set("queue", forKey: "busyFollowUp")
        #expect(BusyFollowUp.mode(for: worker.id, defaults: defaults) == "steer")
        try await view.pressWidget("Queue")
        try await view.wait(for: "scoped Queue") { defaults.string(forKey: key) == "queue" && !showsQueueFallback() }
        defaults.set("unknown", forKey: key)
        #expect(BusyFollowUp.mode(for: worker.id, defaults: defaults) == "queue")
    }

    @Test func modelAndEffortApplyOnlyToReviewedAgent() async throws {
        let (peer, host, worker) = try await fixture()
        let snapshot = try #require(host.snapshot)
        let main = try #require(snapshot.main)
        let root = AgentSettings(agent: main, snapshot: snapshot)
        let choice = ModelChoice(harness: .codex, model: "original", effort: "low")
        #expect(root.name == "Orchestrator")
        #expect(worker.name == "Importer")
        #expect(!root.permits(choice, permission: .workspaceEdit, host: host))
        #expect(worker.permits(choice, permission: .readOnly, host: host))
        await #expect(throws: NativeHostError.stale) {
            try await worker.save(choice, permission: .workspaceEdit, allowEditing: false, host: host)
        }
        #expect(await peer.writes == 0)
        try await worker.save(choice, permission: .workspaceEdit, allowEditing: true, host: host)
        let next = try #require(host.snapshot)
        let result = try #require(next.settingsAgent(worker.id))
        #expect(next.main == main)
        #expect(result.preferences?.permission == "workspace_edit")
        #expect(result.preferences?.model == "original")
        #expect(result.preferences?.effort == "low")
        #expect(!worker.permits(choice, permission: .workspaceEdit, host: host))
        let current = AgentSettings(agent: result, snapshot: next)
        try await current.save(.init(harness: .codex, model: "original"), permission: .readOnly,
                               allowEditing: false, host: host)
        #expect(host.snapshot?.settingsAgent(worker.id)?.preferences?.effort == nil)
        #expect(host.snapshot?.settingsAgent(worker.id)?.preferences?.permission == "read_only")
        #expect(await peer.writes == 2)
    }

    @Test func fullAccessRequiresConfirmationAndHostSupport() async throws {
        let (peer, host, worker) = try await fixture()
        let snapshot = try #require(host.snapshot)
        let root = AgentSettings(agent: try #require(snapshot.main), snapshot: snapshot)
        let choice = try #require(worker.choice)
        #expect(root.availablePermissions == [.readOnly])
        #expect(!root.permits(choice, permission: .fullAccess, host: host))
        #expect(worker.availablePermissions == [.readOnly, .workspaceEdit, .fullAccess])
        #expect(AgentPermission.fullAccess.expands(.workspaceEdit))
        #expect(!AgentPermission.fullAccess.expands(.fullAccess))
        await #expect(throws: NativeHostError.stale) {
            try await worker.save(choice, permission: .fullAccess, allowEditing: false, host: host)
        }
        #expect(await peer.writes == 0)
        try await worker.save(choice, permission: .fullAccess, allowEditing: true, host: host)
        let current = try #require(host.snapshot)
        let saved = AgentSettings(agent: try #require(current.settingsAgent(worker.id)), snapshot: current)
        #expect(saved.permission == .fullAccess)
        try await saved.save(choice, permission: .workspaceEdit, allowEditing: false, host: host)
        #expect(host.snapshot?.settingsAgent(worker.id)?.preferences?.permission == "workspace_edit")
        #expect(host.snapshot?.main == snapshot.main)
        #expect(await peer.writes == 2)
    }

    @Test func fullAccessNeedsExplicitConfirmationFromThePermissionSheet() async throws {
        let (peer, host, worker) = try await fixture()
        let editor = ChatPermissionEditor(host: host, review: worker)
        let view = HostedView(editor.environment(\.accessibilityEnabled, true))
        defer { view.close() }
        func control(_ id: String) -> HostedWidgetElement? {
            view.widgetElements(scanVisibleContent: true).first { $0.id == "chat-permission-" + id }
        }
        try await view.wait(for: "access controls") { control("full_access")?.isEnabled == true }
        try #require(control("full_access")).press()
        try await view.wait(for: "proposed expansion") { control("save")?.isEnabled == true }
        try #require(control("save")).press()
        try await view.wait(for: "separate access confirmation") { view.window.attachedSheet?.contentView != nil }
        #expect(await peer.writes == 0)
        #expect(host.snapshot?.settingsAgent(worker.id)?.preferences?.permission == "read_only")
        let sheet = try #require(view.window.attachedSheet)
        sheet.ignoresMouseEvents = true
        sheet.alphaValue = 0
        func confirm(_ node: NSView) -> NSButton? {
            if let button = node as? NSButton, button.title == "Allow full access and save" { return button }
            for child in node.subviews {
                if let button = confirm(child) { return button }
            }
            return nil
        }
        let content = try #require(sheet.contentView)
        try #require(confirm(content)).performClick(nil)
        try await view.wait(for: "confirmed access expansion") {
            host.isReady && host.snapshot?.settingsAgent(worker.id)?.preferences?.permission == "full_access"
        }
        #expect(host.snapshot?.main?.preferences?.permission == "read_only")
        #expect(await peer.writes == 1)
    }

    @Test func pausedLaunchCanOnlyLowerAccessForTheSameQueueAndModel() async throws {
        let (peer, host, worker) = try await fixture()
        func review() async throws -> AgentSettings {
            await host.refresh()
            let snapshot = try #require(host.snapshot)
            return AgentSettings(agent: try #require(snapshot.settingsAgent(worker.id)), snapshot: snapshot)
        }
        await peer.pauseLaunch("first", canReduce: false)
        let locked = try await review()
        let choice = try #require(locked.choice)
        #expect(!locked.permits(choice, permission: .readOnly, host: host))
        await peer.pauseLaunch("first", canReduce: true)
        let earlier = try await review()
        #expect(earlier.reductionOnly)
        #expect(earlier.restriction?.contains("You can lower access") == true)
        #expect(earlier.restriction?.contains("Resume queue") == true)
        #expect(earlier.permits(choice, permission: .workspaceEdit, host: host))
        await peer.simulate(.switchedAccount)
        await host.refresh()
        #expect(!earlier.permits(choice, permission: .readOnly, host: host))
        await peer.simulate(.none)
        await peer.pauseLaunch("second", canReduce: true)
        let current = try await review()
        #expect(!earlier.permits(choice, permission: .readOnly, host: host))
        #expect(!current.permits(choice, permission: .fullAccess, host: host))
        #expect(!current.permits(.init(harness: .codex, model: "original"), permission: .readOnly, host: host))
        #expect(!current.permits(.init(harness: .codex, model: choice.model, effort: "low"), permission: .readOnly, host: host))
        let suite = "PausedPermissions.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pane = ChatSettings(host: host, target: current.id) { _ in }
        let settings = HostedView(pane.defaultAppStorage(defaults).environment(\.accessibilityEnabled, true))
        defer { settings.close() }
        try await settings.wait(for: "paused chat permits access changes only") {
            let controls = settings.widgetElements(scanVisibleContent: true)
            return controls.contains { $0.id == "chat-setting-model" && !$0.isEnabled }
                && controls.contains { $0.id == "chat-setting-effort" && !$0.isEnabled }
                && controls.contains { $0.id == "chat-setting-permissions" && $0.isEnabled }
        }
        let editor = ChatPermissionEditor(host: host, review: current)
        let view = HostedView(editor.environment(\.accessibilityEnabled, true))
        defer { view.close() }
        func control(_ id: String) -> HostedWidgetElement? {
            view.widgetElements(scanVisibleContent: true).first { $0.id == "chat-permission-" + id }
        }
        try await view.wait(for: "only reductions enabled") {
            control("read_only")?.isEnabled == true && control("workspace_edit")?.isEnabled == true &&
                control("full_access")?.isEnabled == false && control("save")?.isEnabled == false
        }
        try #require(control("read_only")).press()
        try await view.wait(for: "lower access selected") { control("save")?.isEnabled == true }
        #expect(await peer.writes == 0)
        try #require(control("save")).press()
        try await view.wait(for: "lower access confirmed") {
            host.isReady && host.snapshot?.settingsAgent(current.id)?.preferences?.permission == "read_only"
        }
        let saved = try await review()
        #expect(saved.permission == .readOnly)
        #expect(saved.choice == choice)
        #expect(saved.agent.paused)
        #expect(saved.agent.queue == current.agent.queue)
        #expect(!saved.reductionOnly)
        #expect(!saved.permits(choice, permission: .fullAccess, host: host))
        #expect(await peer.writes == 1)
    }

    @Test func newOrchestratorCanChooseFullAccessButCannotRequestCheckoutEdits() async throws {
        let (peer, host, _) = try await fixture()
        await peer.useNewMain()
        await host.refresh()
        let current = try #require(host.snapshot)
        let agent = try #require(current.main)
        let settings = AgentSettings(agent: agent, snapshot: current)
        let choice = try #require(settings.choice)
        #expect(settings.permission == .fullAccess)
        #expect(settings.availablePermissions == [.readOnly, .fullAccess])
        #expect(settings.permits(choice, permission: .fullAccess, host: host))
        #expect(!settings.permits(choice, permission: .workspaceEdit, host: host))
        #expect(await peer.writes == 0)
    }

    @Test func workspaceDefaultWaitsForReadbackWithStableControls() async throws {
        let (peer, host, _) = try await fixture()
        let main = try #require(host.snapshot?.main?.target)
        let editor = SessionPermissionEditor()
        await peer.changeDefault("read_only")
        let initial = PermissionReadGate()
        let confirmation = PermissionReadGate()
        await peer.holdPermissionRead(until: initial)
        let pane = PermissionSettings(host: host, target: main, editor: editor)
        let view = HostedView(pane.environment(\.accessibilityEnabled, true))
        defer {
            initial.release()
            confirmation.release()
            view.close()
        }
        func control(_ id: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == id }
        }
        let picker = "settings-default-permissions"
        let save = "settings-save-permissions"
        try await view.wait(for: "unverified permission disabled") {
            initial.waiting && editor.busy && control("settings-check-permissions")?.isEnabled == false
        }
        let initialSize = try #require(control("settings-check-permissions")?.frame?.size)
        #expect(!view.widgetElements().contains { $0.role == .progressIndicator })
        initial.release()
        try await view.wait(for: "initial checked default") {
            control(picker)?.isEnabled == true && control(picker)?.value == "Read only"
        }
        #expect(control(picker)?.frame?.size == initialSize)
        await peer.holdPermissionRead(until: confirmation)
        editor.select(.fullAccess)
        try await view.wait(for: "explicit default review") {
            control(save)?.isEnabled == true && control(picker)?.value == "Proposed · Full access"
        }
        let saveSize = try #require(control(save)?.frame?.size)
        try await view.pressWidget("Save default")
        try await view.wait(for: "save remains disabled while awaiting permission readback") {
            confirmation.waiting && editor.busy && control(save)?.isEnabled == false
                && control(picker)?.isEnabled == false
        }
        #expect(control(save)?.label == "Save default")
        #expect(control(save)?.frame?.size == saveSize)
        #expect(control(picker)?.value == "Proposed · Full access")
        #expect(editor.reviewed?.permission == .readOnly)
        editor.select(.workspaceEdit)
        await editor.check(host: host, target: main, saving: .fullAccess)
        #expect(editor.proposed == .fullAccess)
        confirmation.release()
        try await view.wait(for: "confirmed default and unlocked menu") {
            control(save) == nil && control(picker)?.isEnabled == true && control(picker)?.value == "Full access"
        }
        #expect(editor.reviewed?.permission == .fullAccess)
        // A second queued click that reaches the main actor after confirmation is a no-op.
        await editor.check(host: host, target: main, saving: .fullAccess)
        #expect(!editor.busy)
        #expect(editor.issue == nil)
        #expect(await peer.writes == 1)
        #expect(await peer.reads == 2)
    }

    @Test func workspaceDefaultFailureRequiresFreshReview() async throws {
        let (peer, host, _) = try await fixture()
        let main = try #require(host.snapshot?.main?.target)
        let editor = SessionPermissionEditor()
        await editor.check(host: host, target: main)
        await peer.simulate(.unchanged)
        editor.select(.readOnly)
        await editor.check(host: host, target: main, saving: .readOnly)
        #expect(!editor.busy)
        #expect(editor.issue != nil)
        #expect(editor.reviewed?.permission == .fullAccess)
        await editor.check(host: host, target: main, saving: .readOnly)
        #expect(await peer.writes == 1)
        await editor.check(host: host, target: main)
        #expect(editor.issue == nil)
        #expect(editor.proposed == .fullAccess)
        #expect(!editor.busy)
        #expect(await peer.writes == 1)
    }

    @Test func workspaceDefaultRequiresAReviewedValueAndReadback() async throws {
        let (peer, host, worker) = try await fixture()
        let main = try #require(host.snapshot?.main)
        await #expect(throws: NativeHostError.stale) {
            try await SessionPermission.load(host, target: worker.id)
        }
        var setting = try await SessionPermission.load(host, target: main.target)
        #expect(setting.permission == .fullAccess)
        #expect(await peer.reads == 1)
        #expect(await peer.writes == 0)
        for mode in AgentPermission.allCases {
            setting = try await setting.save(mode, host: host)
            #expect(setting.permission == mode)
            #expect(host.snapshot?.main == main)
            #expect(host.snapshot?.settingsAgent(worker.id) == worker.agent)
        }
        #expect(await peer.reads == 4)
        #expect(await peer.writes == 3)
        await peer.simulate(.unchanged)
        await #expect(throws: NativeHostError.stale) {
            try await setting.save(.readOnly, host: host)
        }
        await peer.changeDefault("read_only")
        await #expect(throws: NativeHostError.self) {
            try await setting.save(.workspaceEdit, host: host)
        }
        await peer.changeDefault("unsupported")
        await #expect(throws: NativeHostError.stale) {
            try await SessionPermission.load(host, target: main.target)
        }
        #expect(host.isReady)
        #expect(await peer.writes == 5)
    }

    @Test func accountTargetAndCatalogChangesFailClosedButPermitReplacement() async throws {
        let (peer, host, worker) = try await fixture()
        for cause in [AgentPreferencePeer.Fault.switchedAccount, .staleTarget, .removedModel, .removedEffort] {
            await peer.simulate(cause)
            await host.refresh()
            let snapshot = try #require(host.snapshot)
            let choice = try #require(worker.choice)
            #expect(!worker.permits(choice, permission: .readOnly, host: host))
            if cause == .staleTarget {
                #expect(snapshot.settingsAgent(worker.id) == nil)
                #expect(snapshot.settingsAgent(nil)?.id == "main")
            }
            if cause == .removedModel || cause == .removedEffort {
                let current = AgentSettings(agent: try #require(snapshot.settingsAgent(worker.id)), snapshot: snapshot)
                #expect(current.catalogWarning != nil)
                #expect(!current.permits(choice, permission: .readOnly, host: host))
                #expect(current.permits(.init(harness: .codex, model: "original"), permission: .readOnly, host: host))
            }
        }
        #expect(await peer.writes == 0)
    }

    @Test func idleModelReviewSurvivesUsageRefreshAndRejectsARestriction() async throws {
        let (peer, host, worker) = try await fixture()
        let choice = try #require(worker.choice)
        let editor = ModelEditor(role: .current, host: host, target: worker.id, defaults: .init(), review: worker) { _ in }
        #expect(editor.providerOptions.flatMap(\.models) == ["original", "reviewed"])
        await peer.simulate(.usageSample)
        await host.refresh()
        #expect(editor.providerOptions.flatMap(\.models) == ["original", "reviewed"])
        #expect(worker.permits(choice, permission: .readOnly, host: host))
        await peer.simulate(.usageDenied)
        await host.refresh()
        #expect(editor.providerOptions.isEmpty)
        #expect(!worker.permits(choice, permission: .readOnly, host: host))
        #expect(await peer.writes == 0)
    }

    @Test func effortRemovedDuringSaveCannotBeConfirmed() async throws {
        let (peer, host, worker) = try await fixture()
        let choice = try #require(worker.choice)
        #expect(choice.effort == "high")
        await peer.simulate(.removedEffortAfterSave)
        await host.refresh()
        do {
            try await worker.save(choice, permission: .readOnly, allowEditing: false, host: host)
            Issue.record("The selected effort is no longer advertised")
        } catch {
            #expect((error as? NativeHostError)?.code == "unconfirmed")
        }
        #expect(await peer.writes == 1)
    }

    @Test func unchangedSnapshotIsNeverTreatedAsASuccessfulSave() async throws {
        let (peer, host, worker) = try await fixture()
        await peer.simulate(.unchanged)
        do {
            try await worker.save(.init(harness: .codex, model: "original"), permission: .readOnly,
                                  allowEditing: false, host: host)
            Issue.record("Contradictory receipt accepted")
        } catch {
            #expect((error as? NativeHostError)?.code == "unconfirmed")
        }
        #expect(await peer.writes == 1)
    }

    @Test func scopedModelEditorReportsFailedSaveWithoutExposingPrivateIdentity() async throws {
        let (peer, host, worker) = try await fixture()
        await peer.simulate(.denied)
        let editor = ModelEditor(role: .current, host: host, target: worker.id, defaults: .init(), review: worker) { _ in
            Issue.record("Rejected settings were accepted")
        }
        let view = HostedView(editor.environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.wait(for: "provider choices and effort only") {
            let identifiers = Set(view.widgetElements(scanVisibleContent: true).map(\.id))
            return identifiers.isSuperset(of: ["models-choice-codex-original", "models-choice-codex-reviewed", "models-effort"])
                && !identifiers.contains("models-permissions")
        }
        try await view.clickButton("Save")
        try await view.wait(for: "safe settings rejection") {
            view.displayedText { $0.contains("Settings couldn’t be confirmed") } != nil
        }
        #expect(view.displayedText { $0.contains("private-binding") } == nil)
        #expect(await peer.writes == 1)
    }

    @Test func staleWorkerSettingsDoNotOfferRootEdits() async throws {
        let (peer, host, review) = try await fixture()
        await peer.simulate(.staleTarget)
        await host.refresh()
        let pane = ChatSettings(host: host, target: review.id) { _ in Issue.record("Unexpected navigation") }
        let view = HostedView(pane)
        defer { view.close() }
        try await view.wait(for: "stale worker") { view.displayedText(NativeHostError.stale.message) != nil }
        #expect(await peer.writes == 0)
    }

    @Test func graphPauseAndCameraResetNeverAskForATurn() async throws {
        let (peer, host, _) = try await fixture()
        let suite = "OrbitGraphSettings.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = Workspace(host: host, welcomeDefaults: defaults)
        let graph = RuntimeSetup(workspace: workspace, restoreStatusItem: { "" }, section: .graph,
                                 displayLimit: CGSize(width: 1080, height: 760))
            .defaultAppStorage(defaults)
        let view = HostedView(graph.environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.wait(for: "pause switch") { view.views(NSSwitch.self).count == 1 }
        let toggle = try #require(view.views(NSSwitch.self).first)
        try await view.wait(for: "legacy Graph link reveals Pause orbits") {
            // HostedView.click flushes layout before dispatch. Resolve the deep-link
            // scroll first so that flush cannot move the switch away from the click.
            view.host.layoutSubtreeIfNeeded()
            let rect = toggle.convert(toggle.bounds, to: view.host)
            guard rect.maxY < view.host.bounds.maxY - 20 else { return false }
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return true }
            let center = CGPoint(x: rect.midX, y: rect.midY)
            guard let hit = view.host.hitTest(view.host.convert(center, to: view.host.superview)) else { return false }
            return hit === toggle || hit.isDescendant(of: toggle)
        }
        let bounds = toggle.convert(toggle.bounds, to: view.host)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            #expect(!toggle.isEnabled)
            #expect(toggle.state == .on)
        } else {
            try view.click(CGPoint(x: bounds.midX, y: bounds.midY))
            try await view.wait(for: "saved graph pause") { defaults.bool(forKey: "orbitReduceMotion") }
        }
        let start = workspace.resetSequence
        try await view.clickButton("Reset camera")
        try await view.wait(for: "reset graph camera") { workspace.resetSequence == start + 1 }
        #expect(await peer.writes == 0)
    }

    @Test func widgetSettingsStartWithOnlyTasksEnabled() async throws {
        let (peer, host, _) = try await fixture()
        let suite = "WidgetDefaults.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = Workspace(host: host, welcomeDefaults: defaults)
        let view = HostedView(RuntimeSetup(workspace: workspace, restoreStatusItem: { "" }, section: .widgets,
                                           displayLimit: CGSize(width: 1174, height: 827)))
        defer { view.close() }
        let kinds = WidgetKind.allCases
        try await view.wait(for: "one switch per widget") { view.views(NSSwitch.self).count == kinds.count }
        let controls = view.views(NSSwitch.self).sorted {
            $0.convert($0.bounds, to: view.host).minY < $1.convert($1.bounds, to: view.host).minY
        }
        #expect(controls.count == 17)
        for (kind, control) in zip(kinds, controls) {
            #expect(control.state == (kind == .tasks ? .on : .off))
        }
        #expect(view.window.attachedSheet == nil)
        #expect(await peer.writes == 0)
    }

    @Test func sidebarGitHubKeepsSettingsOpenWithoutAnotherSheet() async throws {
        let (peer, host, _) = try await fixture()
        // Demo mode keeps the test independent of local CLI hosts and credentials.
        let workspace = Workspace(demo: true, host: host)
        workspace.sheet = .setup
        let view = HostedView(RuntimeSetup(workspace: workspace, restoreStatusItem: { "" }, section: .appearance,
                                           displayLimit: CGSize(width: 1080, height: 760),
                                           onClose: workspace.closeSettings)
            .environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.clickButton("GitHub")
        try await view.wait(for: "embedded GitHub pane") {
            view.widgetElements().contains { $0.id == "pane-settings-github" }
        }
        #expect(view.window.attachedSheet == nil)
        #expect(workspace.sheet?.id == WorkspaceSheet.setup.id)
        try await view.clickButton("Chat appearance")
        try await view.wait(for: "sidebar still switches pages") {
            view.widgetElements().contains { $0.id == "pane-settings-messages-square" }
        }
        try await view.clickButton("Done")
        try await view.wait(for: "close restores workspace") { workspace.sheet == nil }
        #expect(await peer.writes == 0)
    }
}
