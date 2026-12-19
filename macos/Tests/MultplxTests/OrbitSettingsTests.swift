import SwiftUI
import Testing
@testable import Multplx

/// Two chats share a provider. The original main is restricted, the new main
/// can choose Full access and only the worker can choose Workspace edit.
private actor AgentPreferencePeer: NativeHostTransport {
    enum Fault { case none, switchedAccount, staleTarget, removedModel, removedEffort, unchanged, denied }
    private var fault: Fault = .none
    private var cursor = 1
    private var model = "reviewed"
    private var effort: String? = "high"
    private var permission = "read_only"
    private var revision = 4
    private var defaultPermission = "full_access"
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
            let provider: [String: Any] = [
                "id": "codex", "state": "connected", "account": fault == .switchedAccount ? "different" : "binding",
                "account_display": "te…@ex… · Dept… · plus", "version": "fixture",
                "models": fault == .removedModel ? ["original"] : ["original", "reviewed"],
                "efforts": ["original": ["low"], "reviewed": fault == .removedEffort ? ["low"] : ["low", "high"]]
            ]
            let snapshot: [String: Any] = ["owner_id": "owner", "home_id": "home", "cursor": cursor,
                                           "observed_at_ms": 10, "service": "foreground", "read_only": false,
                                           "agents": [agent("main"), agent("worker")], "providers": [provider]]
            return try frame("snapshot", ["snapshot": snapshot])
        }
        if op == "settings" {
            let action = try #require(request["action"] as? [String: String])
            let supplied = try #require(request["target"] as? NSDictionary)
            #expect(supplied.isEqual(to: target("main")))
            if action == ["kind": "permissions"] {
                reads += 1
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
        let view = HostedView(FollowUpSetting(target: worker.id)
            .defaultAppStorage(defaults).environment(\.accessibilityEnabled, true))
        func showsInterruption() -> Bool {
            view.widgetElements().contains { $0.id == "settings-busy-interruption" }
        }
        defer { view.close() }
        view.window.displayIfNeeded()
        await Task.yield()
        #expect(!showsInterruption())
        try view.click(CGPoint(x: view.host.bounds.maxX - 43, y: view.host.bounds.midY))
        try await view.wait(for: "scoped Steer") { defaults.string(forKey: key) == "steer" && showsInterruption() }
        defaults.set("queue", forKey: "busyFollowUp")
        #expect(BusyFollowUp.mode(for: worker.id, defaults: defaults) == "steer")
        try await view.pressWidget("Queue")
        try await view.wait(for: "scoped Queue") { defaults.string(forKey: key) == "queue" && !showsInterruption() }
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
        let editor = ModelEditor(role: .current, host: host, target: current.id, defaults: .init(), review: current) { _ in }
        let view = HostedView(editor)
        defer { view.close() }
        try await view.wait(for: "only the permission selector enabled") {
            let menus = view.views(NSPopUpButton.self)
            return menus.count == 4 && menus.filter(\.isEnabled).count == 1
        }
        #expect(await peer.writes == 0)
        try await current.save(choice, permission: .readOnly, allowEditing: false, host: host)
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
        let view = HostedView(editor.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom))
        defer { view.close() }
        try await view.wait(for: "provider, model, effort and permissions") { view.views(NSPopUpButton.self).count == 4 }
        try view.click(CGPoint(x: view.host.bounds.midX + 172, y: view.host.bounds.maxY - 38))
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
        let workspace = Workspace(host: host)
        let suite = "OrbitGraphSettings.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let graph = RuntimeSetup(workspace: workspace, restoreStatusItem: { "" }, section: .graph,
                                 displayLimit: CGSize(width: 1174, height: 827))
            .defaultAppStorage(defaults)
        let view = HostedView(graph.environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.wait(for: "pause switch") { view.views(NSSwitch.self).count == 1 }
        let toggle = try #require(view.views(NSSwitch.self).first)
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
        #expect(!workspace.companionTools.visible)
        #expect(await peer.writes == 0)
    }

    @Test func sidebarGitHubOpensOnlyTheCompanion() async throws {
        let (peer, host, _) = try await fixture()
        let workspace = Workspace(host: host)
        let view = HostedView(RuntimeSetup(workspace: workspace, restoreStatusItem: { "" }, section: .graph,
                                           displayLimit: CGSize(width: 1174, height: 827)))
        defer { view.close() }
        // The hidden scroll view exposes each navigation control's focus frame beside
        // its document. Require a one-to-one mapping before using the live order.
        let sections = SetupSection.navigation
        let index = try #require(sections.firstIndex(of: .github))
        func sidebarFrames() -> [CGRect] {
            let scrolls = view.views(NSScrollView.self)
            guard scrolls.count >= 2,
                  let sidebar = scrolls.min(by: { $0.bounds.width < $1.bounds.width }) else { return [] }
            return sidebar.contentView.subviews
                .filter { $0 !== sidebar.documentView && !$0.bounds.isEmpty }
                .map { $0.convert($0.bounds, to: view.host) }
                .sorted { $0.minY < $1.minY }
        }
        try await view.wait(for: "settings sidebar rows") { sidebarFrames().count == sections.count }
        let frames = sidebarFrames()
        try #require(frames.count == sections.count)
        let frame = frames[index]
        #expect(!workspace.companionTools.visible)
        try view.click(CGPoint(x: frame.midX, y: frame.midY))
        try await view.wait(for: "GitHub route") { workspace.companionTools.selection == .github }
        #expect(workspace.companionTools.visible)
        #expect(workspace.sheet?.id == WorkspaceSheet.companion.id)
        #expect(await peer.writes == 0)
    }
}
