import SwiftUI
import Testing
@testable import Multplx

/// A workspace with one active worker. Direct suggestions settings may only
/// write to its main target and never send a message or start a provider.
private actor SuggestionSettingsPeer: NativeHostTransport {
    enum Fault { case none, conflict, unchanged, stale }
    private var enabled: Bool?
    private let holdReply: AsyncStream<Void>?
    private var turnID: String?
    private let fault: Fault
    private var cursor = 1
    private(set) var changes = [Bool]()

    init(enabled: Bool? = false, fault: Fault = .none, holdReply: AsyncStream<Void>? = nil) {
        self.enabled = enabled
        self.fault = fault
        self.holdReply = holdReply
        turnID = holdReply == nil ? nil : "active-turn"
    }

    func exchange(_ data: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let request = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let op = try #require(request["op"] as? String)
        let activeTurn = turnID
        func target(_ agent: String) -> [String: Any] {
            var value: [String: Any] = [
                "home_id": "home", "owner_id": "owner", "epoch": 1, "conversation_id": agent, "task_id": agent,
                "attempt_id": "attempt", "generation": 1, "revision": 1, "execution_id": "execution"
            ]
            if agent == "main" { value["turn_id"] = activeTurn }
            return value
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
                ["name": name, "target": target(name), "state": name == "main" && activeTurn != nil ? "busy" : "idle",
                 "provider": "codex",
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
        if fault != .stale { cursor += 1 }
        let receiptCursor = cursor
        if let holdReply {
            // A completed turn may be projected before the original settings
            // response arrives, whether that write committed or was rejected.
            turnID = nil
            cursor += 1
            observe(.changed(owner: "owner", cursor: UInt64(cursor)))
            for await _ in holdReply {}
        }
        if fault == .stale {
            return try frame("error", ["code": "stale_target", "message": "Turn finished"])
        }
        return try frame("receipt", ["status": "saved", "message": "Saved", "cursor": receiptCursor])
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

    @Test(arguments: [true, false])
    func workspaceToggleFromWorkerChatRequiresAnExplicitChangeAndSurvivesReopening(_ startingValue: Bool) async throws {
        let peer = SuggestionSettingsPeer(enabled: startingValue)
        let host = await connect(peer)
        let initial = try #require(PromptSuggestionPreference(host.snapshot))
        #expect(initial.enabled == startingValue)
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
            let elements = view.widgetElements(scanVisibleContent: true)
            let disclosures = ["Titles and suggestions can count toward plan limits", "one title per new chat"]
            return toggle()?.isEnabled == true && disclosures.allSatisfy { text in
                elements.contains { $0.value.contains(text) || $0.label.contains(text) }
            }
        }
        #expect(await peer.changes.isEmpty)
        try #require(toggle()).press()
        try await view.wait(for: "confirmed preference change") {
            host.isReady && host.snapshot?.promptSuggestionsEnabled == !startingValue
        }
        #expect(host.snapshot?.settingsAgent(worker.target) == worker)
        await #expect(throws: NativeHostError.stale) { try await initial.save(!startingValue, host: host) }
        #expect(await peer.changes == [!startingValue])
        let reopened = await connect(peer)
        let saved = try #require(PromptSuggestionPreference(reopened.snapshot))
        #expect(saved.enabled == !startingValue)
        try await saved.save(startingValue, host: reopened)
        #expect(reopened.snapshot?.promptSuggestionsEnabled == startingValue)
        #expect(await peer.changes == [!startingValue, startingValue])
    }

    @Test(arguments: [false, true])
    func turnCompletionKeepsPendingConsentAndCheckAgainUntilExplicitRefresh(_ saved: Bool) async throws {
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let peer = SuggestionSettingsPeer(fault: saved ? .none : .stale, holdReply: gate.stream)
        let host = await connect(peer)
        let reviewed = try #require(PromptSuggestionPreference(host.snapshot))
        try #require(reviewed.target.turnID == "active-turn")
        let suite = "PromptSuggestions.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let page = ChatSettings(host: host, target: nil) { _ in }
        let view = HostedView(page.defaultAppStorage(defaults).environment(\.accessibilityEnabled, true))
        defer { view.close() }
        func control(_ id: String) -> HostedWidgetElement? {
            view.widgetElements(scanVisibleContent: true).first { $0.id == id }
        }
        let toggle = "settings-prompt-suggestions"
        let check = "settings-check-prompt-suggestions"
        try await view.wait(for: "settings during a turn") {
            control(toggle)?.isEnabled == true && control("settings-default-permissions") != nil
        }
        try #require(control(toggle)).press()
        try await view.wait(for: "turn completion before settings reply") {
            host.isReady && host.snapshot?.main?.target.turnID == nil &&
                host.snapshot?.promptSuggestionsEnabled == saved
        }
        #expect(control(toggle)?.isEnabled == false)
        #expect(control(check) == nil)
        #expect(await peer.changes == [true])
        gate.continuation.finish()

        // A receipt alone cannot confirm a write against another target.
        let issue = saved ? "Change unconfirmed" : "Couldn’t save prompt suggestions"
        try await view.wait(for: "explicit verification after the turn changed") {
            control(check)?.isEnabled == true
        }
        #expect(view.widgetElements(scanVisibleContent: true).contains {
            $0.value.contains(issue) || $0.label.contains(issue)
        })
        #expect(control(toggle)?.isEnabled == false)
        try #require(control(check)).press()
        try await view.wait(for: "reviewed the current setting") {
            control(toggle)?.isEnabled == true && control(check) == nil
        }
        #expect(host.snapshot?.promptSuggestionsEnabled == saved)
        await #expect(throws: NativeHostError.stale) { try await reviewed.save(true, host: host) }
        #expect(await peer.changes == [true])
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
