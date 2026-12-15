import Foundation

extension NativeHostSnapshot {
    /// A selection frozen by the shell stays exact. A missing worker is never
    /// interpreted as a request to configure the orchestrator.
    func settingsAgent(_ target: NativeTarget?) -> NativeAgent? {
        guard let target else { return main }
        return agents.first { $0.target == target }
    }
}

enum AgentPermission: String, CaseIterable, Identifiable {
    case readOnly = "read_only"
    case workspaceEdit = "workspace_edit"

    var id: Self { self }
    var title: String { self == .readOnly ? "Read only" : "Workspace edit" }
}

/// One reviewed combination of agent, provider identity, capabilities and
/// preference revision. Saves are never replayed on a refreshed target.
struct AgentSettings: Identifiable, Sendable {
    var id: NativeTarget { agent.target }
    let agent: NativeAgent
    let provider: NativeProviderInfo?
    let eligible: [NativeProviderInfo]
    var preferences: NativePreferences? { agent.preferences }

    init(agent: NativeAgent, snapshot: NativeHostSnapshot) {
        self.agent = agent
        provider = snapshot.providers.first { $0.id == agent.provider }
        let ids = agent.preferences?.providers ?? (agent.provider == "codex" ? ["codex"] : [])
        let canSwitch = agent.target.taskID == "main" && agent.target.sessionID == nil &&
            agent.target.turnID == nil && agent.state == "idle" && !agent.paused && agent.hasPendingEffects != true
        eligible = snapshot.providers.filter {
            ids.contains($0.id) && ($0.id == agent.provider || canSwitch) &&
                !$0.models(for: agent.target.taskID == "main" ? "orchestrator" : agent.role).isEmpty
        }
    }

    var name: String { agent.target.taskID == "main" ? "Orchestrator" : agent.name }

    var choice: ModelChoice? {
        guard let model = preferences == nil ? agent.requestedModel : preferences?.model,
              let harness = ChatHarness(rawValue: agent.provider) else { return nil }
        return ModelChoice(harness: harness, model: model, effort: preferences?.effort ?? "default")
    }

    var permission: AgentPermission? { preferences.flatMap { AgentPermission(rawValue: $0.permission) } }

    var availablePermissions: [AgentPermission] {
        AgentPermission.allCases.filter { preferences?.permissions.contains($0.rawValue) == true }
    }

    var catalogWarning: String? {
        guard preferences != nil, let choice, let provider, ProviderAccount(provider).status == .connected else { return nil }
        if !ProviderAccount(provider).models.contains(choice.model) {
            return "The selected model is no longer available. Choose a replacement before sending."
        }
        if choice.effort != "default" && !choice.efforts(in: provider).contains(choice.effort) {
            return "Choose a supported reasoning effort before sending."
        }
        return nil
    }

    var restriction: String? {
        if agent.archived { return "Archived conversations can’t be changed." }
        if agent.target.turnID != nil || !agent.queue.isEmpty {
            return "Wait for this turn and its queue to finish before changing the model."
        }
        guard let preferences else {
            return agent.target.taskID == "main" ? nil : "This workspace can’t change this agent’s settings."
        }
        guard preferences.editable else { return preferences.reason ?? "This agent’s settings are locked." }
        guard let permission, availablePermissions.contains(permission) else {
            return "The workspace couldn’t confirm this agent’s permissions."
        }
        guard !eligible.isEmpty else {
            return "Connect the assigned provider to edit this conversation."
        }
        return nil
    }

    private struct Request: Encodable, Sendable {
        let target: NativeTarget
        let provider, account, model: String
        let effort: String?
        let permission: String
        let revision: UInt64
    }

    @MainActor func permits(_ choice: ModelChoice, permission: AgentPermission, host: NativeHostStore) -> Bool {
        host.isReady && matchesSelection(choice, permission: permission, host: host)
    }

    @MainActor func matchesSelection(_ choice: ModelChoice, permission: AgentPermission, host: NativeHostStore) -> Bool {
        guard host.hasLiveSnapshot, restriction == nil, let preferences,
              let selected = eligible.first(where: { $0.id == choice.harness.rawValue }),
              let snapshot = host.snapshot, let current = snapshot.settingsAgent(id),
              current.preferences == preferences, current.provider == agent.provider,
              !current.archived, current.queue.isEmpty,
              AgentSettings(agent: current, snapshot: snapshot).eligible.contains(selected),
              availablePermissions.contains(permission),
              selected.id == agent.provider || permission == .readOnly,
              ProviderAccount(selected).models.contains(choice.model) else { return false }
        return choice.effort == "default" || choice.efforts(in: selected).contains(choice.effort)
    }

    @MainActor func save(_ choice: ModelChoice, permission: AgentPermission, allowEditing: Bool,
                         host: NativeHostStore) async throws {
        guard permits(choice, permission: permission, host: host),
              let selected = eligible.first(where: { $0.id == choice.harness.rawValue }), let account = selected.account,
              let preferences, permission != .workspaceEdit || self.permission == .workspaceEdit || allowEditing
        else { throw NativeHostError.stale }
        let request = Request(target: id, provider: selected.id, account: account,
                              model: choice.model, effort: choice.effort == "default" ? nil : choice.effort,
                              permission: permission.rawValue, revision: preferences.revision)
        let receipt: NativeReceipt = try await host.request("set_preferences", request)
        guard receipt.status == "saved", host.isReady, let snapshot = host.snapshot,
              let confirmed = snapshot.settingsAgent(id), confirmed.provider == request.provider,
              let current = snapshot.providers.first(where: { $0.id == request.provider }),
              current.account == account, current.version == selected.version, current.accountSource == selected.accountSource,
              ProviderAccount(current).models.contains(request.model),
              let value = confirmed.preferences, value.revision > request.revision,
              value.model == request.model, value.effort == request.effort, value.permission == request.permission
        else {
            throw NativeHostError(code: "unconfirmed",
                message: "Changes couldn’t be confirmed. Reopen Settings to check before trying again.")
        }
    }
}
