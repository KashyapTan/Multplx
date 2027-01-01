import Foundation

/// Projected only by a live host. No ordinary prompt or event can mint this
/// capability. The request carries no destination and no authorization.
struct NativeSecretRequest: Codable, Equatable, Identifiable, Sendable, WidgetSecretRedacted {
    let id, alias: String
    let target: NativeTarget
    let phase, principal, permission: String
    let deadline_ms: UInt64

    var remaining: Duration? {
        let now = Date.now.timeIntervalSince1970 * 1000
        let milliseconds = Double(deadline_ms) - now
        guard milliseconds > 0, milliseconds <= 151_000 else { return nil }
        return .milliseconds(milliseconds)
    }

    func matches(_ other: Self) -> Bool {
        id == other.id && target == other.target && alias == other.alias &&
            principal == other.principal && permission == other.permission
    }
}

/// Capture the vault owner's identity separately from the requesting actor.
/// The host's authenticated principal also binds the project, permission,
/// account and assignment across turns. Neither name nor alias is authority.
struct SecretUseTicket: Identifiable, Equatable, Sendable, WidgetSecretRedacted {
    let request: NativeSecretRequest
    let main: NativeTarget
    let connection, wake: UUID
    let owner, actor: WidgetSecretScope
    let requester: SecretActionRequester
    let role: String
    let project: String?
    var id: String { request.id }
    var localAllowed: Bool { request.permission == "full_access" }

    // A display suffix can change as chats appear. Never store it in the
    // permission, the principal or the requester's identity.
    func threadTitle(in snapshot: PortfolioSnapshot?) -> String? {
        guard request.target.isWorkerThread,
              let suffix = snapshot?.tasks.first(where: { $0.nativeTarget == request.target })?.threadSuffix,
              suffix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        else { return nil }
        return requester.name + " · " + suffix
    }

    @MainActor init?(_ request: NativeSecretRequest, in host: NativeHostStore) {
        guard host.hasLiveSnapshot, let snapshot = host.snapshot,
              snapshot.secretRequests.filter({ $0.id == request.id }) == [request],
              request.remaining != nil, ["pending", "claimed"].contains(request.phase),
              request.id.wholeMatch(of: #/[0-9a-f]{32}/#) != nil,
              request.principal.wholeMatch(of: #/[0-9a-f]{64}/#) != nil,
              request.permission == "workspace_edit" || request.permission == "full_access",
              WidgetSecretVault.validAlias(request.alias),
              let owner = snapshot.widgetSecretScope, owner.principal != nil,
              let main = snapshot.main, !main.archived, !main.paused, main.role == "orchestrator",
              let agent = snapshot.agents.first(where: { $0.target == request.target }),
              !request.target.homeID.isEmpty, request.target.ownerID == snapshot.ownerID,
              request.target.epoch == main.target.epoch,
              request.target.sessionID?.isEmpty == false, request.target.turnID?.isEmpty == false,
              !request.target.executionID.isEmpty, request.target.taskID != "side_chat",
              ["orchestrator", "coordinator", "sub-orchestrator", "worker", "researcher", "reviewer",
               "implementer"].contains(agent.role),
              !agent.archived, !agent.paused, agent.state == "busy", !agent.handoffPending,
              !agent.handoffAccountChanged, agent.compaction?.status != "running",
              let actor = snapshot.secretActorScope(agent) else { return nil }
        self.request = request
        self.main = main.target
        connection = host.connectionGeneration
        wake = host.wakeGeneration
        self.owner = owner
        self.actor = actor
        requester = SecretActionRequester(principal: request.principal, permission: request.permission, name: agent.name)
        role = agent.role
        project = agent.projectID
    }

    /// A newer cursor can arrive before an unrelated projection. Keep the
    /// reviewed draft visible during that gap. Only ready snapshots can act.
    @MainActor func displayed(in host: NativeHostStore) -> Bool {
        !Task.isCancelled && Self(request, in: host) == self
    }

    @MainActor func current(in host: NativeHostStore) -> Bool {
        host.isReady && displayed(in: host)
    }

    @MainActor func ready(in host: NativeHostStore) async -> Bool {
        guard await host.readySnapshot(for: main) != nil else { return false }
        return current(in: host)
    }

    @MainActor func claimed(in host: NativeHostStore) -> Self? {
        guard host.isReady, !Task.isCancelled, let next = host.snapshot?.secretRequests.first(where: { $0.id == id }),
              next.phase == "claimed", request.matches(next), let ticket = Self(next, in: host),
              main == ticket.main, connection == ticket.connection, wake == ticket.wake,
              actor == ticket.actor, owner == ticket.owner, role == ticket.role,
              requester == ticket.requester, project == ticket.project else { return nil }
        return ticket
    }
}

extension NativeHostSnapshot {
    func secretActorScope(_ agent: NativeAgent) -> WidgetSecretScope? {
        guard let provider = providers.first(where: { $0.id == agent.provider }),
              provider.state == "connected", !provider.executionBlocked, provider.executionBlockReason == nil,
              !provider.requiresPlanConsent || provider.planApproved, !provider.id.isEmpty,
              !provider.id.contains("|"), let account = provider.account, !account.isEmpty else { return nil }
        let actor = WidgetSecretScope(homeID: homeID, ownerID: ownerID,
                                      sessionID: workspaceSessionID, account: provider.id + "|" + account)
        return actor.principal == nil ? nil : actor
    }
}
