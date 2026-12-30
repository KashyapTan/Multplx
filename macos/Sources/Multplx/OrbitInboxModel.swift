import SwiftUI

struct InboxScope: Equatable {
    let home, owner: String
    let session: String?

    init?(_ snapshot: NativeHostSnapshot?) {
        guard let snapshot else { return nil }
        home = snapshot.homeID
        owner = snapshot.ownerID
        session = snapshot.workspaceSessionID ?? snapshot.main?.id
    }
}

/// One-shot return position for an approved Settings action. Retain only
/// the request identity and display choices, never its private arguments.
struct InboxSettingsReturn {
    let scope: InboxScope
    let category: InboxCategory
    let search: String
    let depth: Int
    let eventID, proposalID: String
    let origin: NativeTarget

    func matches(_ row: NativeEvent) -> Bool {
        row.id == eventID && row.origin == origin && row.applicationAction?.id == proposalID
            && row.status != "pending" && category.includes(row)
    }
}

@MainActor @Observable final class InboxSession {
    let secrets = SecretUseInbox()
    var routeKey: String?
    @ObservationIgnored private var settingsReturn: InboxSettingsReturn?

    func rememberSettingsReturn(_ row: NativeEvent, category: InboxCategory, search: String, depth: Int,
                                in workspace: Workspace) {
        guard let action = row.applicationAction, let scope = InboxScope(workspace.host.snapshot) else { return }
        settingsReturn = InboxSettingsReturn(scope: scope, category: category, search: search, depth: depth,
                                             eventID: row.id, proposalID: action.id, origin: row.origin)
    }

    func takeSettingsReturn(in workspace: Workspace) -> InboxSettingsReturn? {
        guard workspace.sheet?.id == WorkspaceSheet.activity.id else { return nil }
        defer { cancelSettingsReturn() }
        guard routeKey == nil, let saved = settingsReturn, saved.scope == InboxScope(workspace.host.snapshot) else {
            return nil
        }
        return saved
    }

    func cancelSettingsReturn() { settingsReturn = nil }

    func bind(_ workspace: Workspace) {
        guard !workspace.demo else { return }
        secrets.presence.bind(workspace)
        workspace.host.addObserver { [weak workspace] snapshot in
            guard let workspace, workspace.host.isReady else { return }
            workspace.inbox.secrets.observe(workspace.host, vault: workspace.widgets.extensions.secretVault)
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
        let approvals = secrets.pending.filter { $0.request.target == target }.count
        return prompts + requests + approvals + workspace.application.pendingCount(for: target)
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
        case .all: "All events"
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

    func includes(_ event: NativeEvent) -> Bool {
        guard let kind = Self(rawValue: event.category), kind != .all else { return false }
        return self == .all || self == kind
    }
}

/// Use the host's order for equal milliseconds. The host can distinguish
/// finer timestamps, and older hosts can omit dates entirely.
struct InboxListProjection {
    enum Entry: Identifiable {
        case event(NativeEvent)
        case model(NativeModelRequest)
        case secret(SecretUseTicket)
        case automatic(SecretUseReceipt)

        var id: String {
            switch self {
            case .event(let value): value.id
            case .model(let value): "model-" + value.id
            case .secret(let ticket): "secret-" + ticket.id
            case .automatic(let receipt): "automatic-" + receipt.id.uuidString
            }
        }

        var time: UInt64? {
            switch self {
            case .event(let value): value.timestampMs
            case .model(let value): value.createdAtMs
            case .secret, .automatic: nil
            }
        }
    }

    let entries: [Entry]
    private var order: [String] { entries.map(\.id) }

    init(category: InboxCategory, search: String, rows: [NativeEvent],
         requests: [NativeModelRequest], snapshot: NativeHostSnapshot?, secrets: [SecretUseTicket] = [],
         outcomes: [SecretUseReceipt] = []) {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var items = rows.filter {
            category.includes($0) && !$0.handledByParent(in: snapshot)
                && (query.isEmpty || $0.matches(query, in: snapshot))
        }.map(Entry.event)
        if category == .all || category == .question {
            items += requests.filter { request in
                query.isEmpty || request.title.localizedCaseInsensitiveContains(query)
                    || request.items.contains { $0.name.localizedCaseInsensitiveContains(query) }
            }.map(Entry.model)
        }
        var urgent: [Entry] = []
        if category == .all || category == .permission {
            urgent = secrets.filter {
                query.isEmpty || $0.request.alias.localizedCaseInsensitiveContains(query)
                    || $0.requester.name.localizedCaseInsensitiveContains(query)
                    || "Review secret request".localizedCaseInsensitiveContains(query)
                    || "Run if allowed or review".localizedCaseInsensitiveContains(query)
            }.map(Entry.secret)
            urgent += outcomes.filter {
                query.isEmpty || $0.heading.localizedCaseInsensitiveContains(query)
                    || $0.outcome.title.localizedCaseInsensitiveContains(query)
            }.map(Entry.automatic)
        }
        entries = urgent + items.sorted { ($0.time ?? 0) > ($1.time ?? 0) }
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
        let names = [applicationAction?.actor, applicationAction?.targetName, source(in: snapshot)?.name, answer, inboxOutcome]
        return ([text, inboxStatus, detailTitle] + names.compactMap { $0 }).contains {
            $0.localizedCaseInsensitiveContains(query)
        }
    }

    /// The host composes a standalone activity summary with an actor and
    /// target. In Inbox these have their own fields. Only unpack that exact
    /// format, preserving unfamiliar operation text verbatim.
    func message(expanded: Bool) -> String {
        guard let action = applicationAction, let summary = action.summary, !summary.isEmpty else { return text }
        let subject = [action.actor, action.targetName].compactMap { $0 }.joined(separator: " · ")
        guard text == subject + " — " + summary else { return text }
        if expanded && status == "pending" { return summary }
        return [summary, action.targetName].compactMap { $0 }.joined(separator: " · ")
    }

    /// Preserve the scope of a grant. Closing a prompt, a sent request
    /// or an unconfirmed delivery alone never implies approval.
    var inboxOutcome: String? {
        guard category == "permission" else { return nil }
        if applicationAction != nil {
            switch status {
            case "applied", "approved", "handoff": return "Allowed"
            case "denied": return "Declined"
            default: return nil
            }
        }
        guard let audit = permissionAudit, let choice = audit.choice else { return nil }
        return choice == "approved" ? "Allowed" : audit.decision
    }

    var inboxGlyph: String {
        switch category {
        case "question": return "questionmark.circle"
        case "permission":
            if inboxOutcome == "Declined" { return "xmark.shield" }
            if inboxOutcome?.hasPrefix("Allowed") == true { return "checkmark.shield" }
            return "exclamationmark.shield"
        case "result": return "checkmark.circle"
        default: return "waveform.path.ecg"
        }
    }

    var inboxLabel: String {
        if let outcome = inboxOutcome {
            return status == "uncertain" ? outcome + " · Delivery unconfirmed" : outcome
        }
        if category == "result" { return acknowledged ? "Result · Acknowledged" : "Result" }
        return detailTitle + " · " + inboxStatus
    }

    /// Application proposals address the workspace, but the arrow always
    /// belongs to the requesting conversation. A CLI actor has no chat.
    func chatTarget(in snapshot: NativeHostSnapshot?) -> NativeTarget? {
        guard let snapshot else { return nil }
        if let action = applicationAction {
            guard let id = action.requesterID, id == actorID else { return nil }
            return snapshot.agents.first { $0.id == id && $0.target.ownerID == snapshot.ownerID }?.target
        }
        guard let source = source(in: snapshot), source.target.ownerID == snapshot.ownerID,
              target == nil || target == source.target else { return nil }
        let current = source.target
        if current.belongsToAssignment(origin) { return current }
        // A follow-up advances the revision and removes the original result's
        // actionable target. The transcript still belongs to this same task
        // and attempt. This exception is only for reading the conversation.
        guard category == "result", kind == "result", status == "superseded", target == nil,
              current.taskID == origin.taskID, current.attemptID == origin.attemptID,
              current.generation == origin.generation, current.revision > origin.revision else { return nil }
        return current
    }

    func reviewReason(for text: String) -> String? {
        if let action = applicationAction {
            guard status == "pending" else { return nil }
            if let reason = action.reason, !reason.isEmpty, reason != text {
                return "Multplx policy · " + reason + " Full Access does not cover this change."
            }
            return "Multplx requires separate approval for this workspace change, even with Full Access."
        }
        // The live provider prompt already includes its operation-specific
        // reason. Redacted history may contain only the structured reason.
        guard category == "permission",
              !["Full Access · ", "Read Only · ", "Workspace Edit · "].contains(where: text.hasPrefix)
        else { return nil }
        switch permissionAudit?.reason {
        case "multplx": return "Multplx requires separate review for this operation."
        case "user": return "Your explicit tool approval rule takes precedence over Full Access."
        case "provider": return "The provider requires separate confirmation for this operation."
        case "organization": return "Your organization requires separate approval for this operation."
        case "source": return "The MCP source requires a separate decision for this tool."
        case "authentication": return "Full Access cannot authorize a new sign-in or account grant."
        case "input": return "The provider needs information only you can supply."
        default: return nil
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

    /// Never use a missing or ambiguous transcript row as permission to
    /// navigate to a different reply. Only an absent link uses the legacy
    /// latest-message behavior. Navigation does not mark or send anything.
    @MainActor func openChat(for row: NativeEvent, target: NativeTarget, in workspace: Workspace) -> String? {
        guard current(in: workspace.host.events) == row,
              row.chatTarget(in: workspace.host.snapshot) == target else {
            return "Activity changed. Reopen this item and try again."
        }
        if let message = row.finalMessageID {
            let prefix = row.origin.executionID + ":"
            guard row.category == "result", row.kind == "result", !row.origin.executionID.isEmpty,
                  message.utf8.starts(with: prefix.utf8), message.utf8.count > prefix.utf8.count,
                  workspace.showAgent(target, finalMessageID: message) else {
                return "This result’s original reply is unavailable in the current chat history."
            }
        } else if !workspace.showAgent(target) {
            return "The conversation is unavailable. Reopen this item and try again."
        }
        return nil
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
            && (event.finalMessageID == nil || event.finalMessageID == row.finalMessageID)
            && row.permissionAudit?.reason == event.permissionAudit?.reason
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
