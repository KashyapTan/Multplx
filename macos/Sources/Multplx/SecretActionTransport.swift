import Foundation

private struct SecretReply<Value: Decodable & Sendable>: Decodable, Sendable {
    let value: Value
}

private struct SecretClaim: Decodable, Sendable, WidgetSecretRedacted {
    let claim_id: String
}

private struct SecretDecisionFrame: Encodable, Sendable, WidgetSecretRedacted {
    struct Action: Encodable, Sendable, WidgetSecretRedacted {
        let kind = "secret_use"
        let request: Request
    }
    struct Request: Encodable, Sendable, WidgetSecretRedacted {
        let op, id: String
        let actor: NativeTarget
        let route, claim_id: String?
        let status: SecretActionResult?
    }
    let target: NativeTarget
    let action: Action
}

/// Only the one-shot executor frame contains the user's chosen endpoint.
/// The requester and the decision channel only receive a fixed outcome.
private struct SecretHTTPSFrame: Encodable, Sendable, WidgetSecretRedacted {
    struct Request: Encodable, Sendable, WidgetSecretRedacted {
        let id: String
        let actor: NativeTarget
        let claim_id, credential_revision, url: String
        let bearer: WidgetSecretAuthorization
    }
    struct Result: Decodable, Sendable {
        let status: SecretActionResult
    }
    let target: NativeTarget
    let request: Request
}

enum SecretUseOutcome: Equatable {
    case succeeded, failed, unavailable, unconfirmed, permissionLimit
}

extension SecretUseTicket {
    private func frame(_ op: String, route: String? = nil, claim: String? = nil,
                       result: SecretActionResult? = nil) -> SecretDecisionFrame {
        SecretDecisionFrame(target: main, action: .init(request: .init(
            op: op, id: id, actor: request.target, route: route, claim_id: claim, status: result)))
    }

    @MainActor func reject(in host: NativeHostStore, unavailable: Bool) async {
        guard request.phase == "pending", await ready(in: host) else { return }
        let _: SecretReply<NativeEmpty>? = try? await host.request("settings", frame(unavailable ? "unavailable" : "decline"))
        await refresh(host)
    }

    @MainActor fileprivate func refresh(_ host: NativeHostStore) async {
        guard !Task.isCancelled, host.connectionGeneration == connection, host.wakeGeneration == wake else { return }
        // A same-cursor read started before admission may still be in flight.
        await host.refreshAfterProviderChange()
    }

    func accepts(_ review: SecretActionReview) -> Bool {
        guard review.alias == request.alias, review.scope == owner, review.requestID == id,
              review.requester == requester else { return false }
        switch review.recipient {
        case .https(let url): return SecretActionReview.validDestination(url)
        case .local: return localAllowed
        }
    }

    @MainActor func perform(_ review: SecretActionReview, approval: SecretActionApproval,
                            vault: WidgetSecretVault, in host: NativeHostStore,
                            lease: SecretUsePresence.Lease) async -> SecretUseOutcome {
        guard request.phase == "pending", accepts(review),
              review.requiredApproval == (approval == .saved ? .saved : nil),
              await ready(in: host), lease.current, await vault.isCurrent(review),
              lease.current, current(in: host) else {
            await reject(in: host, unavailable: true)
            return .unavailable
        }
        let route = switch review.recipient {
        case .https: "https"
        case .local: "local"
        }
        host.noteSecretClaim()
        let response: SecretReply<SecretClaim>? = try? await host.request("settings", frame("claim", route: route))
        await refresh(host)
        guard let claim = response?.value, claim.claim_id.wholeMatch(of: #/[0-9a-f]{32}/#) != nil,
              await host.readySnapshot(for: main) != nil,
              let claimed = claimed(in: host), let remaining = claimed.request.remaining else { return .unavailable }

        let transport = SecretActionTransport(host: host, vault: vault, review: review, approval: approval,
                                              ticket: claimed, claim: claim, remaining: remaining, lease: lease)
        let result: SecretActionResult
        let outcome: SecretUseOutcome
        do {
            result = try await vault.perform(review, approval: approval, via: transport)
            outcome = switch result {
            case .succeeded: .succeeded
            case .failed: .failed
            case .unavailable: transport.attempted ? .unconfirmed : .unavailable
            }
        } catch WidgetSecretError.permissionLimit {
            result = .unavailable
            outcome = .permissionLimit
        } catch {
            result = .unavailable
            outcome = transport.attempted ? .unconfirmed : .unavailable
        }
        guard await transport.ready() else { return transport.attempted ? .unconfirmed : .unavailable }
        let receipt: SecretReply<NativeEmpty>? = try? await host.request(
            "settings", frame("finish", claim: claim.claim_id, result: result))
        await refresh(host)
        return receipt == nil && transport.attempted ? .unconfirmed : outcome
    }

    @MainActor fileprivate func beginLocal(_ claim: SecretClaim, in host: NativeHostStore) async throws {
        let _: SecretReply<NativeEmpty> = try await host.request("settings", frame("begin_local", claim: claim.claim_id))
        await refresh(host)
    }
}

/// Only the claim path above can create this transport. Every consumer gets
/// a fresh authorization, including previously approved exact operations.
@MainActor final class SecretActionTransport: WidgetSecretRedacted {
    private let host: NativeHostStore
    private let vault: WidgetSecretVault
    private let review: SecretActionReview
    private let approval: SecretActionApproval
    private let claim: SecretClaim
    private let lease: SecretUsePresence.Lease
    private var ticket: SecretUseTicket
    private var deadline: ContinuousClock.Instant
    private var used = false
    fileprivate private(set) var attempted = false

    fileprivate init(host: NativeHostStore, vault: WidgetSecretVault, review: SecretActionReview,
                     approval: SecretActionApproval, ticket: SecretUseTicket, claim: SecretClaim,
                     remaining: Duration, lease: SecretUsePresence.Lease) {
        self.host = host
        self.vault = vault
        self.review = review
        self.approval = approval
        self.ticket = ticket
        self.claim = claim
        self.lease = lease
        deadline = .now.advanced(by: min(remaining, .seconds(30)))
    }

    fileprivate var current: Bool {
        ContinuousClock.now < deadline && ticket.current(in: host) && ticket.accepts(review)
    }

    fileprivate func ready() async -> Bool {
        guard await ticket.ready(in: host) else { return false }
        return current
    }

    func authorizes(_ review: SecretActionReview, approval: SecretActionApproval) async -> Bool {
        guard self.review === review, self.approval == approval, lease.current,
              await ready() else { return false }
        return lease.current && current
    }

    private func authorized() async -> Bool {
        guard lease.current, await ready(), await vault.isCurrent(review) else { return false }
        return lease.current && current
    }

    func execute(review: SecretActionReview, bearer: WidgetSecretAuthorization) async throws -> SecretActionResult {
        guard !used, self.review === review, bearer.scope == ticket.owner else { throw NativeHostError.stale }
        used = true
        guard await authorized() else { throw NativeHostError.stale }
        let result: SecretActionResult
        switch review.recipient {
        case .https(let url):
            let frame = SecretHTTPSFrame(target: ticket.main, request: .init(
                id: ticket.id, actor: ticket.request.target, claim_id: claim.claim_id,
                credential_revision: review.credentialRevision.uuidString.lowercased(), url: url, bearer: bearer))
            attempted = true
            let reply: SecretReply<SecretHTTPSFrame.Result> = try await host.request("private_https_execute", frame)
            result = reply.value.status
        case .local(let program):
            try await ticket.beginLocal(claim, in: host)
            guard await host.readySnapshot(for: ticket.main) != nil, ContinuousClock.now < deadline,
                  let extended = ticket.claimed(in: host),
                  extended.request.deadline_ms > ticket.request.deadline_ms,
                  let remaining = extended.request.remaining else { throw NativeHostError.stale }
            ticket = extended
            deadline = .now.advanced(by: min(remaining, .seconds(150)))
            guard await authorized() else { throw NativeHostError.stale }
            attempted = true
            let succeeded = await program.run(authorization: bearer) { [weak self] in
                await self?.authorized() == true
            }
            result = succeeded ? .succeeded : .failed
        }
        // Once delivered, losing focus cannot undo a completed action.
        guard await ready(), await vault.isCurrent(review), current else { throw NativeHostError.stale }
        return result
    }
}
