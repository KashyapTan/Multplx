import SwiftUI

@MainActor @Observable final class InboxSession {
    var routeKey: String?

    func bind(_ workspace: Workspace) {
        guard !workspace.demo else { return }
        workspace.host.addObserver { [weak workspace] snapshot in
            guard let workspace, !workspace.reviewGroups.isEnabled, workspace.host.isReady,
                  let counts = snapshot.inboxCounts else { return }
            workspace.notices.updateResults(home: snapshot.homeID, unread: counts.results)
        }
    }

    /// Route through the workspace's normal activation callback. An old
    /// notification never authorizes a replacement target or submits a reply.
    func route(_ key: String?, in workspace: Workspace) -> Bool {
        guard let key, InboxCategory(route: key) != nil else { return false }
        routeKey = key
        workspace.showInbox()
        return true
    }

    func destination(in workspace: Workspace) -> NativeEvent? {
        guard let routeKey else { return nil }
        let feed = workspace.host.events
        return feed.rows.first { row in
            guard let question = feed.question(for: row) else { return false }
            let home = question.kind == "permission" ? workspace.host.home : nil
            return WorkspaceNotice.prompt(question, home: home).inboxRoute == routeKey
        }
    }
}

enum InboxCategory: String, CaseIterable, Identifiable {
    case all, question, permission, update, result

    var id: Self { self }
    var filter: String? { self == .all ? nil : rawValue }
    var title: String {
        switch self {
        case .all: "All"
        case .question: "Questions"
        case .permission: "Approvals"
        case .update: "Updates"
        case .result: "Results"
        }
    }

    init?(route: String) {
        guard let value = Self.allCases.first(where: {
            [.question, .permission, .result].contains($0) && route.hasPrefix("inbox-" + $0.rawValue + ":")
        }) else { return nil }
        self = value
    }

    static func earlier(in events: [NativeEvent], counts: NativeEventCounts) -> [Self] {
        let visible = Dictionary(grouping: events.filter(\.inboxPriority), by: \.category)
        let totals: [(Self, Int)] = [(.question, counts.questions), (.permission, counts.approvals), (.result, counts.results)]
        return totals.compactMap { category, total in
            total > (visible[category.rawValue]?.count ?? 0) ? category : nil
        }
    }

    func groups(in events: [NativeEvent], snapshot: NativeHostSnapshot? = nil) -> [(category: Self, rows: [NativeEvent])] {
        let grouped = Dictionary(grouping: events.filter { !$0.handledByParent(in: snapshot) }, by: \.category)
        return Self.allCases.compactMap { section in
            guard section != .all, self == .all || self == section,
                  let rows = grouped[section.rawValue] else { return nil }
            let sorted = rows.filter(\.inboxPriority) + rows.filter { !$0.inboxPriority }
            return (section, sorted)
        }
    }
}

extension NativeEvent {
    /// Ordinary execution failures go to the recorded parent and remain in
    /// agent Activity. Keep orphaned or stalled reports visible for inspection.
    func handledByParent(in snapshot: NativeHostSnapshot?) -> Bool {
        guard category == "update", kind == "blocked" || kind == "failed",
              let snapshot, let parentID, parentID != origin.conversationID,
              let parent = snapshot.agents.first(where: { $0.id == parentID }),
              parent.target.ownerID == snapshot.ownerID, !parent.archived, !parent.paused else { return false }
        return ["idle", "queued", "waiting", "starting", "busy"].contains(parent.state)
    }

    var inboxPriority: Bool {
        guard target != nil else { return false }
        switch category {
        case "question", "permission": return status == "pending"
        case "result": return !read && ["verified", "delivered"].contains(status)
        default: return false
        }
    }

    var inboxStatus: String {
        switch (category, status) {
        case ("question", "saved"): "Answer saved"
        case ("question", "sent"): "Sent · Awaiting reply"
        case ("question", "answered"): "Answer acknowledged"
        case (_, "uncertain"): "Delivery unconfirmed"
        case ("result", "delivered") where verified && delivered: "Verified · Accepted by parent"
        case ("update", _) where acknowledged: "Acknowledged"
        case ("update", _): kind.capitalized
        default: status.capitalized
        }
    }

    var inboxDate: Date? { timestampMs.map { Date(timeIntervalSince1970: Double($0) / 1_000) } }

    func source(in snapshot: NativeHostSnapshot?) -> NativeAgent? {
        snapshot?.agents.first { $0.id == origin.conversationID && $0.target.homeID == origin.homeID }
    }

    func author(in snapshot: NativeHostSnapshot?) -> String {
        switch actor {
        case "human": return "You"
        case "host": return "Workspace"
        case "provider": return source(in: snapshot)?.provider.capitalized ?? "Provider"
        case "agent":
            guard let actorID else { return "Agent" }
            return snapshot?.agents.first { $0.id == actorID }?.name ?? actorID
        default: return "Unknown sender"
        }
    }

    func evidence(in snapshot: NativeHostSnapshot?) -> NativeEvidence? {
        guard let evidenceID, !evidenceID.isEmpty,
              let records = snapshot?.evidence.filter({ $0.id == evidenceID && $0.target?.belongsToAssignment(origin) == true }),
              records.count == 1 else { return nil }
        return records.first
    }

    func artifact(in snapshot: PortfolioSnapshot?) -> PortfolioArtifact? {
        guard let evidenceID, !evidenceID.isEmpty,
              let matches = snapshot?.artifacts.filter({
                  $0.evidenceID == evidenceID && $0.evidenceTarget?.belongsToAssignment(origin) == true
              }), matches.count == 1 else { return nil }
        return matches.first
    }

    func responses(in events: [NativeEvent]) -> [NativeEvent] {
        guard category == "question" || category == "permission", let questionID, !questionID.isEmpty else { return [] }
        if category == "permission", correlationID?.isEmpty != false { return [] }
        return events.filter {
            $0.questionID == questionID && $0.origin.belongsToAssignment(origin)
                && (category == "question" || ($0.origin == origin && $0.correlationID == correlationID))
                && ["decision", "reply"].contains($0.kind)
        }.reversed()
    }
}

/// Hold the reviewed operation stable as snapshots and page boundaries move.
struct InboxSelection {
    let event: NativeEvent
    let question: NativeQuestion?

    @MainActor func displayed(in feed: NativeEventFeed) -> NativeEvent? {
        guard let row = feed.displayedDetail, matches(row) else { return nil }
        return row
    }

    @MainActor func current(in feed: NativeEventFeed) -> NativeEvent? {
        // Only the feed can validate that the same owner still holds this
        // selection, including when the event also appears in the new head.
        guard let row = feed.detail, matches(row) else { return nil }
        return row
    }

    func matches(_ row: NativeEvent) -> Bool {
        row.id == event.id && row.origin == event.origin && row.kind == event.kind
            && row.category == event.category && row.questionID == event.questionID
            && row.text == event.text && row.evidenceID == event.evidenceID
            && row.correlationID == event.correlationID
    }
}

struct InboxBatch: Identifiable {
    var id: String { latest.id }
    let latest: NativeEvent
    var earlier: [NativeEvent] = []

    /// Collapse repeated progress only. Each report retains its own marker
    /// and source, including when two tasks have identical display names.
    static func group(_ rows: [NativeEvent]) -> [Self] {
        var batches = [Self]()
        var indices = [NativeTarget: Int]()
        for row in rows {
            if row.category == "update", row.kind == "progress" {
                if let index = indices[row.origin] {
                    batches[index].earlier.append(row)
                    continue
                }
                indices[row.origin] = batches.count
            }
            batches.append(Self(latest: row))
        }
        return batches
    }
}
