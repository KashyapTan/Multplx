import CryptoKit
import Foundation
import Observation

private struct EventKey: Encodable, Equatable, Sendable {
    let id: String
    let origin: NativeTarget

    func matches(_ row: NativeEvent) -> Bool {
        row.id == id && row.origin == origin
    }
}

private struct EventRead: Encodable, Sendable {
    let target: NativeTarget
    let scoped: Bool
    let before: String?
    let limit: Int
    let category: String?
    let selected: EventKey?
}

private struct EventReply: Decodable, Sendable {
    let page: NativeEventPage
}

private struct EventMark: Encodable, Sendable {
    let target: NativeTarget
    let eventID: String
    let origin: NativeTarget
    let marker: String

    func requestID() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try encoder.encode(self)).map { String(format: "%02x", $0) }.joined()
    }
}

/// One active filter per surface. Pages are ephemeral and never confer a
/// capability to send. Receipts, permissions and answers use distinct requests.
@Observable @MainActor final class NativeEventFeed {
    @ObservationIgnored private weak var host: NativeHostStore?
    @ObservationIgnored private var subscription: UUID?
    @ObservationIgnored private var operation = UUID()
    @ObservationIgnored private var visited = Set<String>()
    @ObservationIgnored private var marking = Set<String>()
    private let target: NativeTarget?
    private struct Selection {
        let key: EventKey
        let owner, home, category: String
        let recipient: Recipient?
    }

    // Pin the provider binding with the question, ignoring unrelated usage
    // updates. The binding stays in memory and is never a display label.
    struct Recipient: Equatable {
        private let target: NativeTarget
        private let provider: String
        private let account, source, version, state: String?

        init?(_ row: NativeEvent, snapshot: NativeHostSnapshot?) {
            guard let target = row.target else { return nil }
            self.init(target, snapshot: snapshot)
        }

        init?(_ target: NativeTarget, snapshot: NativeHostSnapshot?) {
            guard let snapshot,
                  let agent = snapshot.agents.first(where: { $0.target == target }) else { return nil }
            self.init(agent: agent, snapshot: snapshot)
        }

        init(agent: NativeAgent, snapshot: NativeHostSnapshot) {
            let info = snapshot.providers.first { $0.id == agent.provider }
            target = agent.target
            provider = agent.provider
            account = info?.account
            source = info?.authSource
            version = info?.version
            state = info?.state
        }
    }
    private var selection: Selection?
    private var category: String?
    private var head: NativeEventPage?
    private var loaded: [NativeEvent] = []
    private var next: String?
    private(set) var isLoading = false
    private(set) var problem: NativeHostError?

    init(host: NativeHostStore, target: NativeTarget? = nil) {
        self.host = host
        self.target = target
    }

    // A detail can outlive any number of list pages. Keep only the event
    // address. Current actions always use a fresh projection of that address.
    func pin(_ row: NativeEvent?) {
        guard let row, let head, rows.contains(row) else {
            selection = nil
            return
        }
        selection = Selection(key: EventKey(id: row.id, origin: row.origin),
                              owner: head.ownerID, home: head.homeID, category: row.category,
                              recipient: Recipient(row, snapshot: host?.snapshot))
    }

    func matchesPinnedRecipient(_ row: NativeEvent) -> Bool {
        guard let selection, selection.key.matches(row), let recipient = selection.recipient else { return false }
        return recipient == Recipient(row, snapshot: host?.snapshot)
    }

    var detail: NativeEvent? { isCurrent ? displayedDetail : nil }

    /// Keep the pin on screen while refreshing this exact scope. Commands
    /// must still resolve the event through detail and isCurrent.
    var displayedDetail: NativeEvent? {
        guard sameScope, let selection, let head,
              selection.owner == head.ownerID, selection.home == head.homeID else { return nil }
        if let projected = head.selected, selection.key.matches(projected) { return projected }
        return loaded.first(where: selection.key.matches)
    }

    private func current(_ row: NativeEvent) -> Bool {
        isCurrent && (loaded.contains(row) || detail == row)
    }

    var following: Bool { subscription != nil }
    var hasPage: Bool { sameScope }
    var rows: [NativeEvent] { sameScope ? loaded : [] }
    var task: NativeEventTask? { sameScope ? head?.task : nil }
    var hasMore: Bool { next != nil && isCurrent }
    var hasEarlierPage: Bool { next != nil && hasPage }
    var isCurrent: Bool {
        guard !isLoading, let host, host.isReady, sameScope, let head else { return false }
        return head.cursor == host.snapshot?.cursor && problem == nil
    }

    private var sameScope: Bool {
        guard let head, let snapshot = host?.snapshot,
              head.ownerID == snapshot.ownerID, head.homeID == snapshot.homeID else { return false }
        guard let target else { return true }
        return snapshot.agents.contains { $0.target == target }
    }

    var counts: NativeEventCounts {
        guard let host, host.hasLiveSnapshot, let snapshot = host.snapshot else { return .init() }
        if target == nil, let counts = snapshot.inboxCounts { return counts }
        if isCurrent, let head { return head.counts }
        // Prior hosts only project pending decisions. Do not infer unread
        // results from a delivery, a message or a completed task.
        var counts = NativeEventCounts()
        for question in snapshot.questions where target == nil || target == question.target {
            guard snapshot.actionable(question) else { continue }
            if question.kind == "question" { counts.questions += 1 }
            if question.kind == "permission" { counts.approvals += 1 }
        }
        return counts
    }

    func question(for row: NativeEvent) -> NativeQuestion? {
        isCurrent ? displayedQuestion(for: row) : nil
    }

    func displayedQuestion(for row: NativeEvent) -> NativeQuestion? {
        guard sameScope, loaded.contains(row) || displayedDetail == row,
              let snapshot = host?.snapshot,
              let recipient = row.target, let id = row.questionID, row.status == "pending",
              row.permissionAudit?.choice == nil, row.permissionAudit?.closedAtMs == nil,
              row.kind == row.category, row.kind == "question" || row.kind == "permission",
              // Decisions can outlive a session. Permission is for exactly
              // the provider turn that asked, even under the same assignment.
              row.kind != "permission" || row.origin == recipient,
              let question = snapshot.questions.first(where: { $0.target == recipient && $0.id == id }),
              question.kind == row.kind, snapshot.actionable(question) else { return nil }
        return question
    }

    /// Run in a SwiftUI task scoped to the visible inbox or agent. The host
    /// keeps only the newest invalidation during a burst. No timer polls it.
    func follow(category: String? = nil) async {
        guard let host else { return }
        let token = UUID()
        subscription = token
        defer {
            host.stopEventChanges(token)
            if subscription == token { subscription = nil }
        }
        var first = true
        for await _ in host.eventChanges(token) {
            guard !Task.isCancelled, subscription == token else { return }
            if !first {
                if isCurrent && self.category == category { continue }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard subscription == token else { return }
            }
            first = false
            await refresh(category: category)
        }
    }

    func refreshCurrentCategory() async { await refresh(category: category) }

    func refresh(category: String? = nil) async {
        if let selection, selection.owner != host?.snapshot?.ownerID || selection.home != host?.snapshot?.homeID
            || (category != nil && selection.category != category) {
            self.selection = nil
        }
        if self.category != category || !sameScope {
            self.category = category
            loaded = []
            head = nil
            next = nil
        }
        await read(before: nil)
    }

    func loadMore() async {
        guard !isLoading, hasMore, let next else { return }
        await read(before: next)
    }

    // A visible first page may have no head yet. Only defer to the buffered
    // invalidation when the requested scope is still owned by this host.
    private var awaitingProjection: Bool {
        guard following, let host, host.hasLiveSnapshot else { return false }
        if head != nil { return sameScope }
        guard let target else { return true }
        return host.snapshot?.agents.contains { $0.target == target } == true
    }

    private func read(before: String?, retrySelection: Bool = true) async {
        let token = UUID()
        operation = token
        isLoading = true
        defer { if operation == token { isLoading = false } }
        // A pending invalidation schedules another read through follow().
        // Do not replace a valid page with a stale-target error between reads.
        if let host, before == nil, !host.isReady, awaitingProjection { return }
        guard let host, host.isReady, let snapshot = host.snapshot, let subject = target ?? snapshot.main?.target else {
            problem = host?.problem ?? .stale
            return
        }
        let request = EventRead(target: subject, scoped: target != nil, before: before,
                                limit: before == nil ? min(100, max(40, loaded.count)) : 40, category: category,
                                selected: before == nil ? selection?.key : nil)
        do {
            try Task.checkCancellation()
            // Once a read enters XPC, finish that exchange even if SwiftUI
            // dismisses the view. Only publishing its result is cancellable.
            let reply = try await Task { @MainActor () throws -> EventReply in
                try await host.request("read_events", request)
            }.value
            try Task.checkCancellation()
            guard operation == token else { return }
            let page = reply.page
            guard page.homeID == snapshot.homeID, page.ownerID == snapshot.ownerID else {
                throw NativeHostError.stale
            }
            // The owner may publish a newer cursor before its invalidation
            // reaches Swift. Catch up once. Never mix pages from two cursors.
            if page.cursor > (host.snapshot?.cursor ?? 0) { await host.refresh() }
            guard operation == token else { return }
            if before == nil, awaitingProjection, let current = host.snapshot,
               current.ownerID == page.ownerID, current.homeID == page.homeID,
               page.cursor >= snapshot.cursor, page.cursor <= current.cursor,
               current.cursor > page.cursor || !host.isReady { return }
            guard host.isReady, let current = host.snapshot, current.cursor == page.cursor,
                  current.ownerID == page.ownerID, current.homeID == page.homeID,
                  current.agents.contains(where: { $0.target == subject }),
                  before == nil || head?.cursor == page.cursor else { throw NativeHostError.stale }
            try page.validate(for: request, in: current)
            if let before {
                guard !visited.contains(before), page.nextBefore.map({ !visited.contains($0) }) ?? true,
                      Set(loaded.map(\.id)).isDisjoint(with: page.events.map(\.id)) else {
                    throw NativeHostError.invalidFrame
                }
                visited.insert(before)
                loaded.append(contentsOf: page.events)
            } else {
                // If a click overtook this read and its event is outside the
                // page, keep the previous pin visible through the one retry.
                // isLoading blocks actions until a checked page is committed.
                if retrySelection, let key = selection?.key, key != request.selected,
                   !page.events.contains(where: key.matches) {
                    await read(before: nil, retrySelection: false)
                    return
                }
                head = page
                visited.removeAll()
                loaded = page.events
            }
            next = page.nextBefore
            problem = nil
        } catch is CancellationError {
            return
        } catch {
            if operation == token { problem = error as? NativeHostError ?? .invalidFrame }
        }
    }

    @discardableResult func markRead(_ row: NativeEvent) async throws -> NativeReceipt {
        try await mark(row, marker: "read")
    }

    @discardableResult func acknowledge(_ row: NativeEvent) async throws -> NativeReceipt {
        try await mark(row, marker: "acknowledged")
    }

    private func mark(_ row: NativeEvent, marker: String) async throws -> NativeReceipt {
        guard current(row), row.category == "result" || row.category == "update",
              let host, let main = host.snapshot?.main?.target,
              marking.insert(row.id).inserted else { throw NativeHostError.stale }
        defer { marking.remove(row.id) }
        let request = EventMark(target: main, eventID: row.id, origin: row.origin, marker: marker)
        let receipt: NativeReceipt = try await host.request("mark_event", request, id: request.requestID())
        guard receipt.status == "saved" else { throw NativeHostError(code: receipt.status, message: receipt.message) }
        // The receipt only records the marker. Project the host's actual
        // counts and row states, never optimistic verification or acceptance.
        if !following, host.isReady { await refresh(category: category) }
        return receipt
    }
}

extension NativeQuestion {
    /// Provider input goes back to an active turn. Only ordinary answers
    /// require an open reporting path through the parent assignments.
    func answerBlocker(for agent: NativeAgent?) -> String? {
        guard kind == "question", !id.hasPrefix("codex-input."),
              status == "pending" || status == "unavailable",
              let agent, agent.target == target else { return nil }
        return agent.reportingBlocker
    }
}

extension NativeHostSnapshot {
    func actionable(_ question: NativeQuestion) -> Bool {
        guard pendingForCurrentOwner(question),
              let agent = agents.first(where: { $0.target == question.target }), agent.allowsConversation,
              question.answerBlocker(for: agent) == nil else { return false }
        return questions.filter { $0.target == question.target && $0.id == question.id } == [question]
    }

    func pendingForCurrentOwner(_ question: NativeQuestion) -> Bool {
        !question.id.isEmpty && question.status == "pending" && question.target.ownerID == ownerID
    }
}

private extension NativeEventPage {
    func validate(for request: EventRead, in snapshot: NativeHostSnapshot) throws {
        guard events.count <= request.limit, Set(events.map(\.id)).count == events.count,
              nextBefore == nil || (nextBefore?.isEmpty == false && nextBefore != request.before && !events.isEmpty),
              task == nil || (request.scoped && task?.target == request.target) else {
            throw NativeHostError.invalidFrame
        }
        if let selected {
            guard request.selected?.matches(selected) == true,
                  !events.contains(where: { $0.id == selected.id && $0 != selected }) else {
                throw NativeHostError.invalidFrame
            }
        }
        for row in events + [selected].compactMap({ $0 }) {
            guard !row.id.isEmpty, !row.origin.conversationID.isEmpty, !row.origin.homeID.isEmpty,
                  !request.scoped || (row.origin.conversationID == request.target.conversationID
                      && row.origin.homeID == request.target.homeID && row.origin.taskID == request.target.taskID),
                  request.category == nil || row.category == request.category else { throw NativeHostError.invalidFrame }
            if let action = row.applicationAction {
                guard row.kind == "application", row.category == "permission",
                      !action.id.isEmpty, row.correlationID == action.id, row.questionID == nil,
                      action.conversationID == row.origin.conversationID, action.requesterID == row.actorID,
                      (row.status == "pending") == (row.target != nil) else { throw NativeHostError.invalidFrame }
            }
            if let current = row.target {
                // Application changes are made by the workspace on behalf of
                // the subject. A provider prompt can never use this route.
                let validTarget = row.applicationAction == nil
                    ? current.belongsToAssignment(row.origin) : current == snapshot.main?.target
                guard current.ownerID == snapshot.ownerID, validTarget,
                      snapshot.agents.contains(where: { $0.target == current }) else { throw NativeHostError.stale }
            }
        }
    }
}
