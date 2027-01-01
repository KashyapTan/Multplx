import Foundation
import Testing
@testable import Multplx

/// An in-memory peer for the decision protocol. No service connection, shell,
/// persistent vault, arbitrary arguments or live network traffic.
actor SecretUsePeer: NativeHostTransport {
    enum Fault { case rejected, ambiguous, lostClaim, lostExecution, lostFinish, replacedClaim, expireClaim, staleAccount }
    private var fault: Fault?
    private var snapshot: NativeHostSnapshot
    private var duringClaim: (@Sendable () async -> Void)?
    func beforeClaimReply(_ callback: @escaping @Sendable () async -> Void) { duringClaim = callback }
    private var event: (@Sendable (NativeHostChange) -> Void)?
    private var delayNext = false
    private var delayed: CheckedContinuation<Void, Never>?
    private var pendingExecution: CheckedContinuation<Void, Never>?
    private var afterSend: Bool?
    var held: Bool { delayed != nil }
    func delayFinish(invalidate: Bool) { afterSend = invalidate }
    func release() { delayed?.resume(); delayed = nil }
    func advanceCursor(invalidate: Bool) {
        var updated = NativeHostSnapshot(ownerID: snapshot.ownerID, homeID: snapshot.homeID,
            cursor: snapshot.cursor + 1, service: snapshot.service, readOnly: false, observedAtMs: 1)
        updated.workspaceSessionID = snapshot.workspaceSessionID
        updated.workspaceSessions = snapshot.workspaceSessions
        updated.providers = snapshot.providers
        updated.secretRequests = snapshot.secretRequests
        updated.agents = snapshot.agents
        snapshot = updated
        if invalidate { replaceAccount(0) }
        delayNext = true
        announce()
    }
    private var receipt: String?
    private(set) var calls: [String] = []
    private(set) var outcome: String?
    private var route: String?
    private var executed = false

    init(permission: String, child: Bool = false) {
        func actor(_ task: String, _ name: String, provider: String, role: String) -> NativeAgent {
            let target = NativeTarget(homeID: task, ownerID: "owner", epoch: 1, conversationID: task, taskID: task,
                                      attemptID: "attempt", generation: 1, revision: 1, executionID: "execution",
                                      sessionID: "session-" + task, turnID: "turn")
            return NativeAgent(target: target, name: name, role: role, provider: provider, state: "busy")
        }
        let main = actor("main", "Primary", provider: "one", role: "orchestrator")
        let worker = actor("child", "Delegate", provider: "two", role: "implementer")
        var initial = NativeHostSnapshot(ownerID: "owner", homeID: "main", cursor: 1, service: "foreground",
                                         readOnly: false, observedAtMs: 1)
        initial.agents = child ? [main, worker] : [main]
        initial.providers = ["one", "two"].map { id in
            var provider = NativeProviderInfo(id: id, state: "connected")
            provider.account = id
            return provider
        }
        initial.workspaceSessionID = "main"
        initial.workspaceSessions = [.init(id: "main", title: "Session", updatedAtMs: 1, activeCount: 1, pendingCount: 0)]
        initial.secretRequests = [Self.makeRequest(target: child ? worker.target : main.target, permission: permission)]
        snapshot = initial
    }

    private static func makeRequest(target: NativeTarget, permission: String, alias: String = "work",
                                    principal: String = "a") -> NativeSecretRequest {
        NativeSecretRequest(id: nonce(), alias: alias, target: target, phase: "pending",
                            principal: String(String(repeating: principal, count: 64).prefix(64)), permission: permission,
                            deadline_ms: now + 110_000)
    }

    private static func nonce() -> String { UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "") }
    private static var now: UInt64 { UInt64(Date.now.timeIntervalSince1970 * 1000) }

    func announce() { event?(.changed(owner: snapshot.ownerID, cursor: snapshot.cursor)) }

    func interrupt(_ fault: Fault) { self.fault = fault }

    func replaceAccount(_ index: Int) { snapshot.providers[index].account = "changed" }
    func setActorRole(_ role: String) {
        guard let actor = snapshot.agents.last else { return }
        snapshot.agents[snapshot.agents.count - 1] = NativeAgent(target: actor.target, name: actor.name,
                                                                 role: role, provider: actor.provider, state: "busy")
    }
    func changePhase(_ phase: String, lifetime: UInt64) {
        guard let current = snapshot.secretRequests.first else { return }
        snapshot.secretRequests = [.init(id: current.id, alias: current.alias, target: current.target, phase: phase,
                                         principal: current.principal, permission: current.permission,
                                         deadline_ms: Self.now + lifetime)]
    }
    func remove() { snapshot.secretRequests = [] }

    func requestFromMatchingThreads() {
        for id in ["thread-draft-12AB", "thread-draft-98CD"] {
            let target = NativeTarget(homeID: snapshot.homeID, ownerID: snapshot.ownerID, epoch: 1,
                                      conversationID: id, taskID: id, attemptID: "attempt-" + id,
                                      generation: 1, revision: 1, executionID: "run-" + id,
                                      sessionID: "session-" + id, turnID: "turn-" + id)
            snapshot.agents.append(NativeAgent(target: target, name: "New conversation", role: "worker",
                                               provider: "one", state: "busy"))
        }
        next()
    }

    func next(principal: String = "a", alias: String = "work", permission: String = "full_access") {
        guard let target = snapshot.agents.last?.target else { return }
        snapshot.secretRequests = [Self.makeRequest(target: target, permission: permission, alias: alias, principal: principal)]
        receipt = nil
        outcome = nil
        route = nil
        executed = false
    }

    func exchange(_ data: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        event = observe
        typealias Object = [String: Any]
        func reply(_ value: Object) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["v": 1, "id": id, "type": "settings", "value": value])
        }
        func target(_ object: Any?) throws -> NativeTarget {
            guard let fields = object as? Object else { throw NativeHostError.invalidFrame }
            return try JSONDecoder().decode(NativeTarget.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        guard let frame = try JSONSerialization.jsonObject(with: data) as? Object,
              let op = frame["op"] as? String else { throw NativeHostError.invalidFrame }
        if op == "hello" || op == "snapshot" {
            if delayNext {
                delayNext = false
                await withCheckedContinuation { delayed = $0; pendingExecution?.resume(); pendingExecution = nil }
            }
            let value = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot))
            return try JSONSerialization.data(withJSONObject: ["v": 1, "id": id, "type": "snapshot", "snapshot": value])
        }
        if op == "release_widget_viewer" { return try reply([:]) }
        guard let request = snapshot.secretRequests.first,
              try target(frame["target"]) == snapshot.main?.target, frame["viewer"] == nil else {
            throw NativeHostError.invalidFrame
        }
        if op == "private_https_execute" {
            guard route == "https", request.phase == "claimed", !executed,
                  let body = frame["request"] as? Object, body["id"] as? String == request.id,
                  try target(body["actor"]) == request.target, body["claim_id"] as? String == receipt,
                  let revision = body["credential_revision"] as? String, UUID(uuidString: revision) != nil,
                  revision == revision.lowercased(), let address = body["url"] as? String,
                  SecretActionReview.validDestination(address), (body["bearer"] as? String)?.isEmpty == false,
                  Set(body.keys) == ["actor", "id", "claim_id", "credential_revision", "url", "bearer"]
            else { throw NativeHostError.invalidFrame }
            executed = true
            calls.append(op)
            if fault == .lostExecution { throw NativeHostError.timedOut }
            if let invalidate = afterSend {
                advanceCursor(invalidate: invalidate)
                await withCheckedContinuation { pendingExecution = $0 }
            }
            if fault == .ambiguous { return try reply(["status": "unavailable"]) }
            if fault == .rejected { return try reply(["status": "failed"]) }
            return try reply(["status": "succeeded"])
        }
        guard op == "settings", let action = frame["action"] as? Object, Set(action.keys) == ["kind", "request"],
              action["kind"] as? String == "secret_use", let body = action["request"] as? Object,
              body["id"] as? String == request.id, try target(body["actor"]) == request.target,
              let verb = body["op"] as? String else { throw NativeHostError.invalidFrame }
        calls.append(verb)
        switch verb {
        case "decline", "unavailable":
            guard request.phase == "pending", Set(body.keys) == ["op", "actor", "id"] else { throw NativeHostError.invalidFrame }
            outcome = verb == "decline" ? "declined" : "unavailable"
            remove()
        case "claim":
            guard request.phase == "pending", Set(body.keys) == ["op", "actor", "id", "route"],
                  let kind = body["route"] as? String, kind == "https" || kind == "local" else {
                throw NativeHostError.invalidFrame
            }
            route = kind
            let nonce = Self.nonce()
            receipt = nonce
            changePhase("claimed", lifetime: fault == .expireClaim ? 0 : 28_000)
            await duringClaim?()
            if fault == .lostClaim { throw NativeHostError.timedOut }
            if fault == .replacedClaim { next(principal: "c") }
            if fault == .staleAccount { replaceAccount(0) }
            return try reply(["claim_id": nonce])
        case "begin_local":
            guard route == "local", !executed, request.permission == "full_access", request.phase == "claimed",
                  Set(body.keys) == ["op", "actor", "id", "claim_id"], body["claim_id"] as? String == receipt
            else { throw NativeHostError.invalidFrame }
            executed = true
            changePhase("claimed", lifetime: 145_000)
        case "finish":
            guard request.phase == "claimed", body["claim_id"] as? String == receipt,
                  Set(body.keys) == ["op", "actor", "id", "claim_id", "status"], let result = body["status"] as? String,
                  ["succeeded", "failed", "unavailable"].contains(result), result != "succeeded" || executed
            else { throw NativeHostError.invalidFrame }
            outcome = result
            remove()
            if fault == .lostFinish { throw NativeHostError.timedOut }
        default: throw NativeHostError.invalidFrame
        }
        return try reply([:])
    }
}

@MainActor final class SecretUseFixture {
    let peer: SecretUsePeer
    let host: NativeHostStore
    let vault = WidgetSecretVault.session()
    let owner: WidgetSecretScope
    let presence: SecretUsePresence

    init(permission: String = "full_access", input: String = UUID().uuidString, child: Bool = false,
         presence: SecretUsePresence? = nil) async throws {
        self.presence = presence ?? SecretUsePresence(active: { true })
        let peer = SecretUsePeer(permission: permission, child: child)
        self.peer = peer
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let host = NativeHostStore(home: folder, transport: peer)
        self.host = host
        await host.refresh()
        let scope = try #require(host.snapshot?.widgetSecretScope)
        owner = scope
        try await vault.add(alias: "work", input: WidgetSecretInput(input), in: scope)
    }

    func decision() async throws -> SecretUseDecision {
        let request = try #require(host.snapshot?.secretRequests.first)
        let ticket = try #require(SecretUseTicket(request, in: host))
        let decision = try #require(SecretUseDecision(ticket, host: host, vault: vault, presence: presence))
        await decision.checkSavedPermission()
        return decision
    }

    func approve(_ recipient: SecretActionRecipient, always: Bool = false) async throws -> String {
        let decision = try await decision()
        if decision.review?.recipient != recipient {
            decision.edit()
            await decision.prepare(recipient)
        }
        let review = try #require(decision.review)
        await decision.allow(review, always: always)
        return await peer.outcome ?? "unconfirmed"
    }
}
