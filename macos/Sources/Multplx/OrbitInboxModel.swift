import SwiftUI

@MainActor @Observable final class InboxSession {
    var routeKey: String?

    func bind(_ workspace: Workspace) {
        guard !workspace.demo else { return }
        workspace.host.addObserver { [weak workspace] snapshot in
            guard let workspace, workspace.host.isReady else { return }
            workspace.notices.updateModels(snapshot.modelRequests.map(WorkspaceNotice.model))
            guard !workspace.reviewGroups.isEnabled, let counts = snapshot.inboxCounts else { return }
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

    func pendingCount(for target: NativeTarget, in workspace: Workspace) -> Int {
        guard let snapshot = workspace.host.snapshot else { return 0 }
        let prompts = snapshot.questions.filter { $0.target == target && snapshot.actionable($0) }.count
        let requests = snapshot.modelRequests.filter { $0.target == target }.count
        return prompts + requests + workspace.application.pendingCount(for: target)
    }

    func destination(in workspace: Workspace) -> NativeEvent? {
        guard let routeKey else { return nil }
        let feed = workspace.host.events
        return feed.rows.first { row in
            if let action = row.applicationAction, row.status == "pending", let home = workspace.host.snapshot?.homeID {
                return WorkspaceNotice.application(home: home, id: action.id).inboxRoute == routeKey
            }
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

/// Derive focus from the same filtered order as the rendered rows. A
/// resolved model request can disappear, as can a row matching "pending".
struct InboxListProjection {
    let requests: [NativeModelRequest]
    let groups: [(category: InboxCategory, rows: [NativeEvent])]

    init(category: InboxCategory, search: String, rows: [NativeEvent],
         requests: [NativeModelRequest], snapshot: NativeHostSnapshot?) {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        self.requests = (category == .all || category == .question) ? requests.filter { request in
            query.isEmpty || request.title.localizedCaseInsensitiveContains(query)
                || request.items.contains { $0.name.localizedCaseInsensitiveContains(query) }
        } : []
        let filtered = query.isEmpty ? rows : rows.filter { $0.matches(query, in: snapshot) }
        groups = category.groups(in: filtered, snapshot: snapshot)
    }

    private var order: [String] {
        requests.map { "model-" + $0.id } + groups.flatMap { $0.rows.map(\.id) }
    }

    func focus(after last: String?, previous: Self) -> String? {
        let now = order
        let old = previous.order
        guard let last, let index = old.firstIndex(of: last) else { return now.first }
        let available = Set(now)
        if available.contains(last) { return last }
        return old.dropFirst(index + 1).first(where: available.contains)
            ?? old[..<index].last(where: available.contains) ?? now.first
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

    func matches(_ query: String, in snapshot: NativeHostSnapshot?) -> Bool {
        let names = [applicationAction?.actor, applicationAction?.targetName, source(in: snapshot)?.name]
        return ([text, inboxStatus, detailTitle] + names.compactMap { $0 }).contains {
            $0.localizedCaseInsensitiveContains(query)
        }
    }

    var detailTitle: String {
        switch category {
        case "question": "Question"
        case "permission": applicationAction == nil ? "Permission request" : "Proposed change"
        case "result": "Result"
        case "update": "Update"
        default: "Activity"
        }
    }

    var acceptanceLabel: String {
        guard delivered else { return "No acceptance recorded" }
        return acceptedByUser == true ? "Accepted by you" : "Accepted by parent"
    }

    var inboxStatus: String {
        if kind == "permission", let audit = permissionAudit {
            if let choice = audit.decision {
                return status == "uncertain" ? choice + " · Delivery unconfirmed" : choice
            }
            if audit.closedAtMs != nil || status == "resolved" { return "Closed · No decision recorded" }
        }
        return switch (category, status) {
        case ("question", "saved"): "Answer saved"
        case ("question", "sent"): "Sent · Awaiting reply"
        case ("question", "answered"): "Answer acknowledged"
        case (_, "uncertain"): "Delivery unconfirmed"
        case ("result", "delivered") where verified && delivered: "Verified · " + acceptanceLabel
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
struct InboxSelection: Identifiable {
    let id = UUID()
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

    /// Application approvals address the workspace. The main conversation
    /// can finish a turn while the immutable proposal is under review.
    /// Provider grants still require the original turn without exception.
    func acceptsTarget(_ row: NativeEvent) -> Bool {
        guard matches(row) else { return false }
        if row.target == event.target { return true }
        guard row.kind == "application", row.applicationAction != nil,
              let original = event.target, let current = row.target,
              original.taskID == "main", current.belongsToAssignment(original) else { return false }
        return current.ownerID == original.ownerID && current.epoch == original.epoch
            && current.executionID == original.executionID && current.sessionID == original.sessionID
    }

    private func matchesText(_ row: NativeEvent) -> Bool {
        if row.text == event.text { return true }
        // The host appends the reporting remedy to the original question.
        // A changed body never authorizes a response.
        return row.kind == "question" && row.status == "unavailable" && row.target == nil
            && row.text.hasPrefix(event.text + "\n\n")
    }

    func matches(_ row: NativeEvent) -> Bool {
        row.id == event.id && row.origin == event.origin && row.kind == event.kind
            && row.category == event.category && row.questionID == event.questionID
            && matchesText(row) && row.evidenceID == event.evidenceID
            && row.correlationID == event.correlationID
            && row.applicationAction?.id == event.applicationAction?.id
            && row.applicationAction?.operation == event.applicationAction?.operation
            && row.applicationAction?.targetName == event.applicationAction?.targetName
            && row.applicationAction?.summary == event.applicationAction?.summary
            && row.applicationAction?.reason == event.applicationAction?.reason
            && row.applicationAction?.createdAtMs == event.applicationAction?.createdAtMs
            && row.applicationAction?.actor == event.applicationAction?.actor
            && row.applicationAction?.requesterID == event.applicationAction?.requesterID
            && row.applicationAction?.conversationID == event.applicationAction?.conversationID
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
