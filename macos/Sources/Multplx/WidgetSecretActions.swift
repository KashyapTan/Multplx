import Foundation

enum SecretActionApproval: Equatable, Sendable {
    case once, always, saved
}

enum SecretActionResult: String, Codable, Sendable {
    case succeeded, failed, unavailable
}

/// Native-only snapshot. The app binds this exact instance to the actor and
/// claim. Possession of the displayed metadata alone grants no authority.
final class SecretActionReview: WidgetSecretRedacted, Sendable {
    let requestID: String
    let alias: String
    let scope: WidgetSecretScope
    let requester: SecretActionRequester
    let recipient: SecretActionRecipient
    let credentialRevision: UUID
    let requiredApproval: SecretActionApproval?

    fileprivate init(requestID: String, alias: String, scope: WidgetSecretScope, requester: SecretActionRequester,
                     recipient: SecretActionRecipient, credentialRevision: UUID, automatic: Bool) {
        self.requestID = requestID
        self.alias = alias
        self.scope = scope
        self.requester = requester
        self.recipient = recipient
        self.credentialRevision = credentialRevision
        requiredApproval = automatic ? .saved : nil
    }

    static func validDestination(_ value: String) -> Bool {
        WidgetSecretBinding.validDestination(value)
    }
}

/// Owned exclusively by the vault actor. Host deadlines and one-use claims
/// are authoritative. Keep a bounded, independent replay guard longer than
/// the combined native review, claim and execution windows.
struct SecretActionReviews: WidgetSecretRedacted, Sendable {
    private struct Entry: Sendable {
        let review: SecretActionReview
        var record: WidgetSecretRecord
        var expires: ContinuousClock.Instant
    }

    private var active: [String: Entry] = [:]
    private var consumed: [String: ContinuousClock.Instant] = [:]

    static func validRequestID(_ id: String) -> Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    mutating func issue(_ requestID: String, for record: WidgetSecretRecord, credentialID: UUID,
                        requester: SecretActionRequester, recipient: SecretActionRecipient, automatic: Bool,
                        now: ContinuousClock.Instant = .now) throws -> SecretActionReview {
        active = active.filter { $0.value.expires > now }
        consumed = consumed.filter { $0.value > now }
        guard Self.validRequestID(requestID), consumed[requestID] == nil,
              active[requestID] != nil || active.count < 128 else { throw WidgetSecretError.stale }
        let review = SecretActionReview(requestID: requestID, alias: record.alias, scope: record.scope,
                                        requester: requester, recipient: recipient,
                                        credentialRevision: credentialID, automatic: automatic)
        // Editing a recipient replaces the entire prior review for this request.
        active[requestID] = Entry(review: review, record: record, expires: now.advanced(by: .seconds(150)))
        return review
    }

    func record(_ review: SecretActionReview, now: ContinuousClock.Instant = .now) throws -> WidgetSecretRecord {
        guard let entry = active[review.requestID], entry.review === review, now < entry.expires
        else { throw WidgetSecretError.stale }
        return entry.record
    }

    mutating func claim(_ review: SecretActionReview, approval: SecretActionApproval,
                        now: ContinuousClock.Instant = .now) throws {
        _ = try record(review, now: now)
        guard review.requiredApproval == (approval == .saved ? .saved : nil),
              consumed[review.requestID] == nil, consumed.count < 2048 else { throw WidgetSecretError.unauthorized }
        consumed[review.requestID] = now.advanced(by: .seconds(360))
        active[review.requestID]?.expires = now.advanced(by: .seconds(180))
    }

    mutating func updated(_ review: SecretActionReview, record: WidgetSecretRecord) {
        if active[review.requestID]?.review === review { active[review.requestID]?.record = record }
    }

    mutating func finish(_ review: SecretActionReview) {
        if active[review.requestID]?.review === review { active[review.requestID] = nil }
    }

    func changedScope(_ scope: WidgetSecretScope?) -> Bool {
        active.values.contains { $0.review.scope != scope }
    }

    mutating func invalidate() {
        active.removeAll()
    }
}
