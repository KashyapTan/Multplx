import CryptoKit
import Foundation

/// Store only assignment coordinates. Sessions, turns and host leases can
/// change on reconnect. Never use a stored pin as an action target.
struct ReviewPin: Codable, Hashable {
    let homeID, conversationID, taskID, attemptID: String
    let generation, revision: UInt64

    init(_ target: NativeTarget) {
        homeID = target.homeID
        conversationID = target.conversationID
        taskID = target.taskID
        attemptID = target.attemptID
        generation = target.generation
        revision = target.revision
    }

    func match(in snapshot: NativeHostSnapshot) -> NativeAgent? {
        snapshot.agents.first { $0.target.ownerID == snapshot.ownerID && ReviewPin($0.target) == self }
    }
}

struct ReviewGroup: Codable, Identifiable, Equatable {
    let id: UUID
    let pins: [ReviewPin]
    // A group created from existing deliveries opens ready, without a
    // retroactive alert. Remember a verified wait across app launches.
    var watched = false
    var code: String { String(id.uuidString.prefix(6)) }

    static func storageKey(home: URL, homeID: String, user: uid_t = getuid()) -> String {
        let input = Data("\(user)\0\(home.path)\0\(homeID)".utf8)
        return "orbit.reviewGroups.v1." + SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }

    static func valid(_ groups: [Self]) -> Bool {
        let pins = groups.flatMap(\.pins)
        return groups.allSatisfy { $0.pins.count >= 2 }
            && Set(groups.map(\.id)).count == groups.count
            && Set(pins.map(\.conversationID)).count == pins.count
            && pins.allSatisfy { !$0.homeID.isEmpty && !$0.taskID.isEmpty && $0.taskID != "main"
                && !$0.conversationID.isEmpty && !$0.attemptID.isEmpty }
    }
}

struct ReviewMember {
    let status: String
    var result: NativeEvent?
    var unavailable = false
    var ready: Bool { result?.delivered == true && !unavailable }

    static func selectable(_ agent: NativeAgent, in snapshot: NativeHostSnapshot) -> Bool {
        agent.target.ownerID == snapshot.ownerID && !agent.archived && agent.target.taskID != "main"
            && ["idle", "starting", "busy", "queued", "waiting", "blocked", "completed"].contains(agent.state)
    }

    static func evaluate(_ pin: ReviewPin, in snapshot: NativeHostSnapshot,
                         task: NativeEventTask?, rows: [NativeEvent]) -> Self {
        guard let agent = pin.match(in: snapshot) else {
            return Self(status: "Assignment changed or missing. Select again.", unavailable: true)
        }
        guard selectable(agent, in: snapshot) else {
            return Self(status: agent.portfolioLabel, unavailable: true)
        }
        guard let task, task.target == agent.target, task.state == agent.state,
              agent.parentDelivered == nil || agent.parentDelivered == task.delivered else {
            return Self(status: "Result unavailable", unavailable: true)
        }
        guard let evidence = task.evidenceID, !evidence.isEmpty else {
            if !task.verified && !task.delivered && task.state != "completed" {
                return Self(status: agent.portfolioLabel)
            }
            return Self(status: "Completion unavailable", unavailable: true)
        }
        let matches = rows.filter {
            $0.category == "result" && $0.kind == "result" && $0.target == task.target
                && ReviewPin($0.origin) == pin && $0.evidenceID == evidence
        }
        guard task.state == "completed", task.verified, matches.count == 1, let row = matches.first,
              row.verified, row.delivered == task.delivered,
              row.status == (task.delivered ? "delivered" : "verified") else {
            return Self(status: "Waiting for verified completion", unavailable: true)
        }
        return Self(status: task.delivered ? "Verified and delivered" : "Verified · Awaiting delivery", result: row)
    }
}

struct ReviewProgress {
    let members: [ReviewMember]
    var unavailable: Bool { members.contains(where: \.unavailable) }
    var finished: Int { members.filter(\.ready).count }
    var ready: Bool { members.count >= 2 && finished == members.count }
    var previewAction: String {
        if unavailable { return "Check task status" }
        if ready { return "Compare \(members.count) results" }
        let remaining = members.count - finished
        return remaining == 1 ? "Waiting for 1 result" : "Waiting for \(remaining) results"
    }

    var label: String {
        if unavailable { return "Needs attention · Normal alerts on" }
        if ready { return "Ready to review" }
        return "Waiting · \(finished) of \(members.count) delivered"
    }

    // The main Inbox still owns all read markers and badge counts. Only
    // remove this group's exact unread rows from the generic system alert.
    var groupedUnread: Set<String> {
        guard !unavailable else { return [] }
        return Set(members.compactMap(\.result).filter { !$0.read && !$0.acknowledged }.map(\.id))
    }

    // Both the original assignment and the precise delivered records must
    // still match when a persisted alert is opened. Never send those details
    // through macOS. The route prefix preserves Inbox Results as a fallback.
    private struct Destination: Encodable {
        let storageKey: String
        let groupID: UUID
        let pins: [ReviewPin]
        let events, evidence: [String]
    }

    static let routePrefix = "inbox-result:review-group:"

    func alert(for group: ReviewGroup, storageKey: String) -> WorkspaceNotice? {
        let rows = members.compactMap(\.result)
        guard ready, group.watched, rows.map({ ReviewPin($0.origin) }) == group.pins else { return nil }
        let destination = Destination(storageKey: storageKey, groupID: group.id, pins: group.pins,
                                      events: rows.map(\.id), evidence: rows.compactMap(\.evidenceID))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(destination) else { return nil }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return WorkspaceNotice(key: "review-group-" + group.id.uuidString, title: "Review group \(group.code) ready",
            body: "\(members.count) results are verified and delivered. Compare them in Review Groups.",
            task: nil, inboxRoute: Self.routePrefix + digest)
    }
}
