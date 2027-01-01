import Foundation

extension NativeHostSnapshot {
    /// A selection frozen by the shell stays exact. A missing worker is never
    /// interpreted as a request to configure the orchestrator.
    func settingsAgent(_ target: NativeTarget?) -> NativeAgent? {
        guard let target else { return main }
        return agents.first { $0.target == target } ?? threadPreviews.first { $0.target == target }
    }
}

enum AgentPermission: String, CaseIterable, Identifiable, Sendable {
    case readOnly = "read_only"
    case workspaceEdit = "workspace_edit"
    case fullAccess = "full_access"

    var id: Self { self }

    var title: String {
        switch self {
        case .readOnly: "Read only"
        case .workspaceEdit: "Workspace edit"
        case .fullAccess: "Full access"
        }
    }

    var detail: String {
        switch self {
        case .readOnly: "Agents can inspect files without editing them."
        case .workspaceEdit: "Allows edits in the assigned checkout."
        case .fullAccess: "Agents can run commands, change files outside the project and use the network without asking. Provider, organization and macOS limits still apply."
        }
    }

    var defaultDetail: String {
        self == .workspaceEdit
            ? "Implementers and individual threads can edit their assigned checkout. Sessions without a checkout start with Read only."
            : detail
    }

    func expands(_ previous: Self?) -> Bool {
        switch self {
        case .readOnly: false
        case .workspaceEdit: previous == .readOnly
        case .fullAccess: previous != .fullAccess
        }
    }
}

/// Current access is a snapshot. A workspace default can temporarily narrow
/// worker access without setting a lasting limit on this conversation.
struct WorkerAccess: Equatable, Sendable {
    let effective: AgentPermission
    let limit: AgentPermission

    init?(_ preferences: NativePreferences?) {
        guard let preferences,
              let effective = preferences.workerPermission.flatMap(AgentPermission.init(rawValue:)),
              let limit = preferences.workerPermissionLimit.flatMap(AgentPermission.init(rawValue:)),
              !effective.expands(limit) else { return nil }
        self.effective = effective
        self.limit = limit
    }

    var summary: String {
        if limit == .fullAccess { return "New workers · \(effective.title) (workspace default)" }
        if effective == limit { return "New workers · \(effective.title) (chat limit)" }
        return "New workers · \(effective.title) (workspace default). Chat limit · \(limit.title)"
    }
}

/// A menu action records intent even when it repeats the displayed value.
/// Opening the editor and changing model or effort never count as a choice.
struct ChatPermissionDraft {
    let original: AgentPermission?
    let workers: WorkerAccess?
    private(set) var selection: AgentPermission?

    init(_ review: AgentSettings?) {
        original = review?.permission
        workers = review?.workerAccess
    }

    var permission: AgentPermission? { selection ?? original }
    var pinReadOnly: Bool { selection == .readOnly && workers != nil }

    mutating func select(_ permission: AgentPermission) {
        selection = permission
    }

    var workerSummary: String? {
        guard let workers else { return nil }
        if pinReadOnly && workers.limit != .readOnly {
            return "Save to keep new workers Read only, even if the workspace default changes."
        }
        guard permission == original, original != .fullAccess || workers.effective != original else { return nil }
        return workers.summary
    }

    var canLimitWorkers: Bool {
        guard let workers else { return false }
        return original == .readOnly && workers.limit != .readOnly && selection == nil
    }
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
        let canSwitch = agent.canChooseThreadProvider ||
            agent.target.taskID == "main" && agent.target.sessionID == nil &&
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
        return ModelChoice(harness: harness, model: model, effort: preferences?.effort ?? "default",
                           options: preferences?.options)
    }

    var permission: AgentPermission? { preferences.flatMap { AgentPermission(rawValue: $0.permission) } }

    // Both fields are host-projected for conversations with a worker limit.
    // A direct thread can set its own limit without changing the main chat.
    var workerAccess: WorkerAccess? { WorkerAccess(preferences) }

    var availablePermissions: [AgentPermission] {
        AgentPermission.allCases.filter { preferences?.permissions.contains($0.rawValue) == true }
    }

    var permissionNotice: String? {
        guard let permission, availablePermissions.contains(permission) else { return nil }
        if agent.provider == "cursor", agent.target.sessionID != nil {
            return "Cursor can’t switch into or out of Full access in this session. Choose the default before starting a new one."
        }
        return nil
    }

    var catalogWarning: String? {
        guard preferences != nil, let choice, let provider, ProviderAccount(provider).status == .connected else { return nil }
        if !ProviderAccount(provider).models.contains(choice.model) {
            return "The selected model is no longer available. Choose a replacement before sending."
        }
        if !choice.supportsOptions(in: provider) {
            return "This model’s options changed. Review your choices or reset them to provider defaults."
        }
        if choice.effort != "default" && !choice.efforts(in: provider).contains(choice.effort) {
            return "Choose a supported reasoning effort before sending."
        }
        return nil
    }

    /// Only a failed launch identified by the host can offer this exception.
    /// It never opens model editing or resumes a paused queue.
    var reductionOnly: Bool {
        preferences?.canReduceAccess == true && preferences?.editable == false &&
            agent.paused && !agent.queue.isEmpty && agent.target.turnID == nil && !agent.archived &&
            permission == .fullAccess && availablePermissions.contains(.fullAccess) &&
            availablePermissions.count > 1 && choice != nil && !eligible.isEmpty && catalogWarning == nil
    }

    var restriction: String? {
        if agent.archived { return "Archived conversations can’t be changed." }
        if reductionOnly {
            return "Review the paused messages before selecting Resume queue. You can lower access in Chat → Permissions."
        }
        if agent.target.turnID == nil && agent.paused && !agent.queue.isEmpty {
            return permissionNotice ?? "Review the paused messages and select Resume queue before changing settings."
        }
        if agent.target.turnID != nil || !agent.queue.isEmpty {
            return "Wait for this turn and its queue to finish before changing settings."
        }
        guard let preferences else {
            return agent.target.taskID == "main" ? nil : "This workspace can’t change this agent’s settings."
        }
        guard preferences.editable else { return preferences.reason ?? "This agent’s settings are locked." }
        guard let permission, availablePermissions.contains(permission) else {
            return "Permissions unavailable. Check the provider and reopen Settings."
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
        let options: [String: String]?
        let permission: String
        let pinReadOnly: Bool?
        let permissionOnly: Bool?
        let revision: UInt64
    }

    @MainActor func permits(_ choice: ModelChoice, permission: AgentPermission, host: NativeHostStore) -> Bool {
        host.isReady && matchesSelection(choice, permission: permission, host: host)
    }

    @MainActor func matchesSelection(_ choice: ModelChoice, permission: AgentPermission, host: NativeHostStore) -> Bool {
        guard host.hasLiveSnapshot, let preferences,
              let selected = eligible.first(where: { $0.id == choice.harness.rawValue }),
              let snapshot = host.snapshot, let current = snapshot.settingsAgent(id),
              current.preferences == preferences, current.provider == agent.provider,
              availablePermissions.contains(permission),
              ProviderAccount(selected).models.contains(choice.model) else { return false }
        let latest = AgentSettings(agent: current, snapshot: snapshot)
        guard latest.eligible.contains(where: selected.matchesModelReview) else { return false }
        if reductionOnly {
            guard latest.reductionOnly, current.queue == agent.queue,
                  choice == self.choice, permission != .fullAccess else { return false }
        } else if restriction != nil || latest.restriction != nil {
            return false
        }
        return choice.supportsOptions(in: selected) &&
            (choice.effort == "default" || choice.efforts(in: selected).contains(choice.effort))
    }

    @MainActor func save(_ choice: ModelChoice, permission: AgentPermission, allowEditing: Bool,
                         pinReadOnly: Bool = false, permissionOnly: Bool = false, host: NativeHostStore) async throws {
        guard !permissionOnly || choice == self.choice,
              !pinReadOnly || (permission == .readOnly && workerAccess != nil),
              permits(choice, permission: permission, host: host),
              let selected = eligible.first(where: { $0.id == choice.harness.rawValue }), let account = selected.account,
              let preferences, !permission.expands(self.permission) || allowEditing
        else { throw NativeHostError.stale }
        let request = Request(target: id, provider: selected.id, account: account,
                              model: choice.model, effort: choice.effort == "default" ? nil : choice.effort,
                              options: choice.options, permission: permission.rawValue, pinReadOnly: pinReadOnly ? true : nil,
                              permissionOnly: permissionOnly ? true : nil, revision: preferences.revision)
        if host.snapshot?.threadPreviews.contains(where: { $0.target == id }) == true {
            let local = WorkerThreadChoice(provider: selected.id, account: account, model: choice.model,
                                           effort: request.effort, options: choice.options, permission: permission.rawValue,
                                           pinReadOnly: request.pinReadOnly)
            try host.threadCreation.choose(local, for: agent)
            return
        }
        let receipt: NativeReceipt = try await host.request("set_preferences", request)
        guard receipt.status == "saved", host.isReady, let snapshot = host.snapshot,
              let confirmed = snapshot.settingsAgent(id), confirmed.provider == request.provider,
              let current = snapshot.providers.first(where: { $0.id == request.provider }),
              current.account == account, current.version == selected.version, current.accountSource == selected.accountSource,
              ProviderAccount(current).models.contains(request.model),
              request.effort == nil || choice.efforts(in: current).contains(choice.effort),
              let value = confirmed.preferences, value.revision > request.revision,
              value.model == request.model, value.effort == request.effort, value.permission == request.permission,
              value.options == request.options, choice.supportsOptions(in: current),
              value.permissions.contains(request.permission),
              confirmsWorkerLimit(value, permission: permission, pinned: pinReadOnly)
        else {
            throw NativeHostError(code: "unconfirmed",
                message: "Changes couldn’t be confirmed. Reopen Settings to check before trying again.")
        }
    }

    private func confirmsWorkerLimit(_ value: NativePreferences, permission: AgentPermission, pinned: Bool) -> Bool {
        if pinned {
            let access = WorkerAccess(value)
            return access?.effective == .readOnly && access?.limit == .readOnly
        }
        if permission == self.permission, let workerAccess {
            return WorkerAccess(value)?.limit == workerAccess.limit
        }
        return true
    }
}
