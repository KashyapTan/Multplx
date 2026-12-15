import Foundation

struct NativeEventCounts: Codable, Equatable, Sendable {
    var questions = 0
    var approvals = 0
    var results = 0

    enum CodingKeys: String, CodingKey {
        case questions, approvals
        case results = "unread_results"
    }
}

extension NativeEventCounts {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        questions = try values.decode(Int.self, forKey: .questions)
        approvals = try values.decode(Int.self, forKey: .approvals)
        results = try values.decode(Int.self, forKey: .results)
        guard questions >= 0, approvals >= 0, results >= 0 else { throw NativeHostError.invalidFrame }
    }
}

/// The immutable subject of a fact can outlive an execution. Only target is
/// eligible for current actions, and only after checking the latest snapshot.
struct NativeEvent: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let origin: NativeTarget
    var target: NativeTarget?
    let category, kind, status, text: String
    var timestampMs: UInt64?
    let actor: String
    var actorID, parentID, correlationID, questionID, evidenceID: String?
    var verified = false
    var delivered = false
    var read = false
    var acknowledged = false

    enum CodingKeys: String, CodingKey {
        case id, origin, target, category, kind, status, text, actor, verified, delivered, read, acknowledged
        case timestampMs = "timestamp_ms", actorID = "actor_id", parentID = "parent_id"
        case correlationID = "correlation_id", questionID = "question_id", evidenceID = "evidence_id"
    }
}

struct NativeEventTask: Codable, Equatable, Sendable {
    let target: NativeTarget
    var parentID: String?
    let role, name: String
    var text, projectID: String?
    var acceptedAtMs: UInt64?
    let state: String
    var evidenceID: String?
    let verified, delivered: Bool
    let dependencies: [NativeTarget]

    enum CodingKeys: String, CodingKey {
        case target, role, name, text, state, verified, delivered, dependencies
        case parentID = "parent_id", projectID = "project_id", acceptedAtMs = "accepted_at_ms"
        case evidenceID = "evidence_id"
    }
}

struct NativeEventPage: Codable, Sendable {
    let ownerID, homeID: String
    let cursor: UInt64
    let counts: NativeEventCounts
    let events: [NativeEvent]
    var nextBefore: String?
    var task: NativeEventTask?
    var selected: NativeEvent?

    enum CodingKeys: String, CodingKey {
        case ownerID = "owner_id", homeID = "home_id", cursor, counts, events, nextBefore = "next_before", task, selected
    }
}
