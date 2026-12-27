import SwiftUI
import Testing
@testable import Multplx

/// A workspace with one active worker. Direct suggestions settings may only
/// write to its main target and never send a message or start a provider.
private actor SuggestionSettingsPeer: NativeHostTransport {
    enum Fault { case none, conflict, unchanged }
    private var enabled: Bool?
    private let fault: Fault
    private var cursor = 1
    private(set) var changes = [Bool]()

    init(enabled: Bool? = false, fault: Fault = .none) {
        self.enabled = enabled
        self.fault = fault
    }

    func exchange(_ data: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let request = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let op = try #require(request["op"] as? String)
        func target(_ agent: String) -> [String: Any] {
            ["home_id": "home", "owner_id": "owner", "epoch": 1, "conversation_id": agent, "task_id": agent,
             "attempt_id": "attempt", "generation": 1, "revision": 1, "execution_id": "execution"]
        }
        func frame(_ type: String, _ payload: [String: Any]) throws -> Data {
            var result = payload
            result["v"] = 1
            result["type"] = type
            result["id"] = id
            return try JSONSerialization.data(withJSONObject: result)
        }
        if op == "hello" || op == "snapshot" {
            let prefs: [String: Any] = ["model": "fixture", "editable": true, "permission": "read_only",
                                        "permissions": ["read_only", "full_access"], "revision": 1]
            let agents: [[String: Any]] = ["main", "worker"].map { name in
                ["name": name, "target": target(name), "state": "idle", "provider": "codex",
                 "role": name == "main" ? "orchestrator" : "researcher", "preferences": prefs]
            }
            let provider: [String: Any] = ["id": "codex", "state": "connected", "account": "example",
                                           "version": "fixture", "models": ["fixture"]]
            var snapshot: [String: Any] = ["home_id": "home", "owner_id": "owner", "cursor": cursor,
                "agents": agents, "providers": [provider], "observed_at_ms": 1, "service": "foreground", "read_only": false]
            snapshot["prompt_suggestions_enabled"] = enabled
            return try frame("snapshot", ["snapshot": snapshot])
        }
        try #require(op == "settings")
        let supplied = try #require(request["target"] as? NSDictionary)
        try #require(supplied.isEqual(to: target("main")))
        let action = try #require(request["action"] as? [String: Any])
        if action["kind"] as? String == "permissions" {
            return try frame("settings", ["value": ["permission": "full_access"]])
        }
        try #require(action["kind"] as? String == "set_prompt_suggestions")
        let expected = try #require(action["expected"] as? Bool)
        let proposed = try #require(action["enabled"] as? Bool)
        try #require(expected == enabled && proposed != expected)
        changes.append(proposed)
        if fault == .conflict {
            return try frame("error", ["code": "conflict", "message": "Setting changed"])
        }
        if fault == .none { enabled = proposed }
        cursor += 1
        return try frame("receipt", ["status": "saved", "message": "Saved", "cursor": cursor])
    }
}

@Suite(.serialized) @MainActor
struct PromptSuggestionSettingsTests {
    private func connect(_ peer: SuggestionSettingsPeer) async -> NativeHostStore {
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        return host
    }

    @Test func workspaceToggleFromWorkerChatRequiresAnExplicitChangeAndSurvivesReopening() async throws {
        let peer = SuggestionSettingsPeer()
        let host = await connect(peer)
        let initial = try #require(PromptSuggestionPreference(host.snapshot))
        #expect(!initial.enabled)
        let worker = try #require(host.snapshot?.agents.first { $0.target.taskID == "worker" })
        let suite = "PromptSuggestions.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let page = ChatSettings(host: host, target: worker.target) { _ in }
        let view = HostedView(page.defaultAppStorage(defaults).environment(\.accessibilityEnabled, true))
        defer { view.close() }
        func toggle() -> HostedWidgetElement? {
            view.widgetElements(scanVisibleContent: true).first { $0.id == "settings-prompt-suggestions" }
        }
        try await view.wait(for: "prompt suggestions control and disclosure") {
            toggle()?.isEnabled == true && view.widgetElements(scanVisibleContent: true).contains {
                $0.value.contains("Suggestions count toward plan limits") || $0.label.contains("Suggestions count toward plan limits")
            }
        }
        #expect(await peer.changes.isEmpty)
        try #require(toggle()).press()
        try await view.wait(for: "confirmed opt-in") { host.isReady && host.snapshot?.promptSuggestionsEnabled == true }
        #expect(host.snapshot?.settingsAgent(worker.target) == worker)
        await #expect(throws: NativeHostError.stale) { try await initial.save(true, host: host) }
        #expect(await peer.changes == [true])
        let reopened = await connect(peer)
        let enabled = try #require(PromptSuggestionPreference(reopened.snapshot))
        #expect(enabled.enabled)
        try await enabled.save(false, host: reopened)
        #expect(reopened.snapshot?.promptSuggestionsEnabled == false)
        #expect(await peer.changes == [true, false])
    }

    @Test func noFallbackOnOlderHostsAndNoImplicitRetryAfterAnUnconfirmedSave() async throws {
        let old = SuggestionSettingsPeer(enabled: nil)
        let older = await connect(old)
        #expect(older.isReady)
        #expect(PromptSuggestionPreference(older.snapshot) == nil)
        #expect(await old.changes.isEmpty)
        for fault in [SuggestionSettingsPeer.Fault.unchanged, .conflict] {
            let peer = SuggestionSettingsPeer(fault: fault)
            let host = await connect(peer)
            let initial = try #require(PromptSuggestionPreference(host.snapshot))
            await #expect(throws: NativeHostError.stale) { try await initial.save(false, host: host) }
            do {
                try await initial.save(true, host: host)
                Issue.record("The receipt did not confirm the setting")
            } catch {
                #expect(MutationOutcome.afterDispatch(error) == (fault == .conflict ? .failed : .uncertain))
            }
            #expect(host.snapshot?.promptSuggestionsEnabled == false)
            #expect(await peer.changes == [true])
        }
    }
}
