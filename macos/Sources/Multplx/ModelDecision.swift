import Foundation
import Observation
import OSLog

/// A host-issued batch contains only unresolved assignments. Chat text is
/// never a source of choices, recipients, identifiers or authority.
struct NativeModelRequest: Codable, Hashable, Identifiable, Sendable {
    struct Item: Codable, Hashable, Identifiable, Sendable {
        let id, name, role, reason: String
        var suggested: [String]?
        var projectName, suggestedEffort: String?
        enum CodingKeys: String, CodingKey {
            case id = "task_id", name, role, reason, suggested
            case projectName = "project_name", suggestedEffort = "suggested_effort"
        }

        func initialChoice(for option: Option) -> ModelResponse.Choice {
            let effort = suggestedEffort.flatMap { option.efforts.contains($0) ? $0 : nil }
            return .init(taskID: id, optionID: option.id, effort: effort)
        }
    }

    struct Option: Codable, Hashable, Identifiable, Sendable {
        let id, provider, model: String
        let efforts: [String]
        var controls: [ModelControl]?
    }

    let id, revision: String
    let target: NativeTarget
    let items: [Item]
    let options: [Option]
    var createdAtMs: UInt64?

    enum CodingKeys: String, CodingKey {
        case id, revision, target, items, options, createdAtMs = "created_at_ms"
    }

    var isWellFormed: Bool {
        !id.isEmpty && !revision.isEmpty && !items.isEmpty &&
            Set(items.map(\.id)).count == items.count && Set(options.map(\.id)).count == options.count &&
            items.allSatisfy { !$0.id.isEmpty && !$0.name.isEmpty } &&
            options.allSatisfy { !$0.id.isEmpty && !$0.provider.isEmpty && !$0.model.isEmpty &&
                Set($0.efforts).count == $0.efforts.count }
    }

    // Keep duplicate names distinguishable after a selection replaces the
    // role subtitle. Ordinals describe the displayed rows, never routing.
    func title(for item: Item) -> String {
        let matches = items.filter { $0.name == item.name }
        guard matches.count > 1 else { return item.name }
        let projects = Set(matches.compactMap(\.projectName).filter { !$0.isEmpty })
        var label = item.name
        if projects.count > 1, let project = item.projectName, !project.isEmpty {
            label = project + " · " + label
        }
        guard projects.count != matches.count,
              let index = matches.firstIndex(where: { $0.id == item.id }) else { return label }
        return "\(index + 1) · \(label)"
    }

    var title: String { items.count == 1 ? "Choose a model" : "Choose models for \(items.count) tasks" }
}

/// Pin account identity without retaining sign-in links, credentials or
/// changing usage counters. Only a validated masked projection is displayed.
struct ModelReview: Identifiable, Equatable {
    fileprivate struct Account: Equatable {
        let binding, source, label, version: String?
        let state: String
        let blocked: Bool
        var available: Bool { state == "connected" && !blocked }

        func sameIdentity(as other: Account?) -> Bool {
            binding == other?.binding && source == other?.source
        }
    }

    let request: NativeModelRequest
    let sender: String
    let startBlocker: String?
    fileprivate let accounts: [String: Account]
    fileprivate let workers: [String: NativeTarget]
    var id: String { request.id }

    init?(_ request: NativeModelRequest, in snapshot: NativeHostSnapshot?) {
        guard let snapshot, request.target.ownerID == snapshot.ownerID,
              snapshot.modelRequests.filter({ $0.id == request.id }) == [request],
              let agent = snapshot.agents.first(where: { $0.target == request.target }), !agent.archived else { return nil }
        self.request = request
        sender = agent.name
        let tasks = Set(request.items.map(\.id))
        let children = snapshot.agents.filter {
            tasks.contains($0.target.taskID) && $0.parentID == request.target.conversationID
        }
        workers = children.reduce(into: [:]) { $0[$1.target.taskID] = $1.target }
        // A child's reporting route includes the requesting coordinator itself.
        // Its projected blocker also covers archived or closed ancestors.
        startBlocker = agent.reportingBlocker ?? children.compactMap(\.reportingBlocker).first
        accounts = snapshot.providers.reduce(into: [:]) { labels, info in
            labels[info.id] = Account(binding: info.account, source: info.authSource,
                                      label: ProviderAccount.maskedLabel(info.accountDisplay, provider: info.id),
                                      version: info.version, state: info.state, blocked: info.executionBlocked)
        }
    }

    func available(_ option: NativeModelRequest.Option) -> Bool {
        // Older projections may supply authoritative options without provider metadata.
        accounts[option.provider]?.available ?? true
    }

    func permits(_ choices: [ModelResponse.Choice]) -> Bool {
        (choices.isEmpty || startBlocker == nil) && choices.allSatisfy { choice in
            request.options.contains { $0.id == choice.optionID && available($0) }
        }
    }

    func sameAuthority(as other: ModelReview) -> Bool {
        request == other.request && workers == other.workers && startBlocker == other.startBlocker &&
        request.options.allSatisfy { option in
            let account = accounts[option.provider]
            let previous = other.accounts[option.provider]
            return account?.binding == previous?.binding && account?.source == previous?.source &&
                available(option) == other.available(option)
        }
    }

    // A worker can advance the expected cursor before the response snapshot
    // arrives. Confirm this receipt against the full host batch collection,
    // never a filtered Inbox page. New writes still require isReady.
    func confirms(_ receipt: NativeReceipt, in snapshot: NativeHostSnapshot) -> Bool {
        guard receipt.status == "saved", snapshot.cursor >= receipt.cursor,
              snapshot.ownerID == request.target.ownerID,
              snapshot.agents.contains(where: { $0.target == request.target && !$0.archived }) else { return false }
        let tasks = Set(request.items.map(\.id))
        return !snapshot.modelRequests.contains { batch in
            batch.id == id || (batch.target.conversationID == request.target.conversationID &&
                batch.items.contains { tasks.contains($0.id) })
        }
    }

    func detail(_ option: NativeModelRequest.Option) -> String {
        let provider = option.provider.capitalized
        guard let label = accounts[option.provider]?.label else { return provider }
        return provider + " · " + label
    }

    func matches(for item: NativeModelRequest.Item, search: String) -> [NativeModelRequest.Option] {
        let suggested = Set(item.suggested ?? [])
        let words = search.lowercased().split { !$0.isLetter && !$0.isNumber }
        let matches = request.options.filter { option in
            guard available(option) else { return false }
            let line = (option.model + " " + detail(option)).lowercased()
            return words.allSatisfy { line.contains($0) }
        }
        return matches.filter { suggested.contains($0.id) } + matches.filter { !suggested.contains($0.id) }
    }
}

struct ModelResponse: Encodable, Sendable {
    struct Choice: Encodable, Equatable, Sendable {
        let taskID, optionID: String
        var effort: String?
        var options: [String: String]?

        func valid(for option: NativeModelRequest.Option) -> Bool {
            optionID == option.id && ModelControl.supports(options, controls: option.controls) &&
                (effort.map(option.efforts.contains) ?? true)
        }

        mutating func setOption(_ id: String, _ value: String?) {
            var selection = options ?? [:]
            selection[id] = value
            options = selection.isEmpty ? nil : selection
        }
    }
    let target: NativeTarget
    let requestID, revision: String
    let cancel: Bool
    let choices: [Choice]

    init?(_ request: NativeModelRequest, choices: [Choice], cancel: Bool) {
        guard request.isWellFormed else { return nil }
        if cancel {
            guard choices.isEmpty else { return nil }
        } else {
            guard choices.count == request.items.count, Set(choices.map(\.taskID)) == Set(request.items.map(\.id)),
                  choices.allSatisfy({ choice in
                      guard let option = request.options.first(where: { $0.id == choice.optionID }) else { return false }
                      return choice.valid(for: option)
                  }) else { return nil }
        }
        self.choices = choices
        self.cancel = cancel
        target = request.target
        requestID = request.id
        revision = request.revision
    }
}

/// The host mints an option ID for a specific account, installation, model
/// and control set. Never substitute a different ID by matching display text.
struct ModelPickerDraft {
    enum Change: String {
        case assignment, account, provider, model

        var prompt: String {
            switch self {
            case .assignment: "This assignment changed. Choose a model again."
            case .account: "This account changed. Confirm your choice by selecting a model again."
            case .provider: "This provider is unavailable. Wait for it to reconnect or choose another model."
            case .model: "The model or its options changed. Choose an available model."
            }
        }
    }

    private struct Selection {
        let provider, model: String
        let account: ModelReview.Account?
        let choice: ModelResponse.Choice
    }

    private(set) var review: ModelReview
    private var selections: [String: Selection] = [:]
    private(set) var changes: [String: Change] = [:]
    private static let log = Logger(subsystem: "com.kashyaptan.multplx", category: "Model picker")

    init(_ review: ModelReview) { self.review = review }

    subscript(task: String) -> ModelResponse.Choice? {
        get { changes[task] == nil ? selections[task]?.choice : nil }
        set {
            guard let choice = newValue, choice.taskID == task,
                  let option = review.request.options.first(where: { $0.id == choice.optionID }),
                  choice.valid(for: option), review.available(option) else { return }
            selections[task] = Selection(provider: option.provider, model: option.model,
                                         account: review.accounts[option.provider], choice: choice)
            changes[task] = nil
        }
    }

    var choices: [ModelResponse.Choice] { review.request.items.compactMap { self[$0.id] } }

    mutating func reconcile(_ current: ModelReview) {
        guard review != current else { return }
        let previous = review.request
        let request = current.request
        let ids = Set(request.items.map(\.id))
        selections = selections.filter { ids.contains($0.key) }
        changes = changes.filter { ids.contains($0.key) }
        for item in request.items {
            let id = item.id
            guard let selection = selections[id] else { continue }
            guard previous.id == request.id, previous.target.belongsToAssignment(request.target),
                  let old = previous.items.first(where: { $0.id == id }),
                  old.name == item.name, old.role == item.role, old.projectName == item.projectName,
                  sameWorker(review.workers[id], current.workers[id]) else {
                changes[id] = .assignment
                selections[id] = nil
                continue
            }
            let account = current.accounts[selection.provider]
            let option = request.options.first { $0.id == selection.choice.optionID }
            if account?.available == false || (selection.account != nil && account == nil) {
                // Hold the original choice through a temporary verification gap.
                changes[id] = .provider
            } else if selection.account?.sameIdentity(as: account) == false ||
                        (selection.account == nil && (account?.binding != nil || account?.source != nil)) {
                changes[id] = .account
                selections[id] = nil
            } else if let option, option.provider == selection.provider, option.model == selection.model,
                      selection.choice.valid(for: option) {
                changes[id] = nil
            } else {
                changes[id] = .model
                // A missing option can return during a catalog refresh. An
                // incompatible replacement must never revive the old choice.
                if option != nil { selections[id] = nil }
            }
        }
        // Report categories only. Never log a task, provider or account identifier.
        let reasons = Set(changes.values.map(\.rawValue)).sorted().joined(separator: ",")
        var fields: [String] = []
        if previous.target != request.target { fields.append("target") }
        if previous.revision != request.revision { fields.append("revision") }
        if previous.items != request.items { fields.append("items") }
        if previous.options != request.options { fields.append("options") }
        if review.accounts.keys != current.accounts.keys { fields.append("providers") }
        for (provider, now) in current.accounts {
            guard let old = review.accounts[provider], old != now else { continue }
            if old.binding != now.binding { fields.append("account") }
            if old.source != now.source { fields.append("source") }
            if old.label != now.label { fields.append("label") }
            if old.version != now.version { fields.append("version") }
            if old.state != now.state { fields.append("state") }
            if old.blocked != now.blocked { fields.append("executionBlocked") }
        }
        if review.startBlocker != current.startBlocker { fields.append("reportingBlocker") }
        if review.sender != current.sender { fields.append("sender") }
        if review.workers != current.workers { fields.append("workers") }
        let changed = fields.joined(separator: ",")
        Self.log.debug("Refresh fields=\(changed, privacy: .public) affected=\(reasons, privacy: .public)")
        review = current
    }

    private func sameWorker(_ old: NativeTarget?, _ new: NativeTarget?) -> Bool {
        guard let old, let new else { return old == new }
        return old.belongsToAssignment(new)
    }
}

enum ModelRequestStatus: Equatable {
    case waiting
    case open(ModelReview)
    case closed(String)

    static func resolved(_ review: ModelReview, in snapshot: NativeHostSnapshot) -> Self {
        let workers = review.workers.values.compactMap { target in
            snapshot.agents.first { $0.target.belongsToAssignment(target) }
        }
        guard workers.count == review.request.items.count else { return .closed("This request is no longer open.") }
        let single = workers.count == 1
        if workers.allSatisfy({ $0.state == "cancelled" }) {
            return .closed(single ? "The task was cancelled." : "The tasks were cancelled.")
        }
        if workers.allSatisfy({ $0.state == "completed" }) {
            return .closed(single ? "The task is complete." : "The tasks are complete.")
        }
        if workers.allSatisfy({ $0.requestedModel != nil && $0.provider != "pending" }) {
            return .closed(single ? "A model has already been selected." : "Models have already been selected.")
        }
        return .closed("This request is no longer open.")
    }
}

/// A request can be revised while a response is in flight. The write guard
/// must span every revision, entry point and reconnect for that request.
struct ModelRequestIDs {
    private var ids = Set<String>()
    var isEmpty: Bool { ids.isEmpty }
    func contains(_ request: NativeModelRequest) -> Bool { ids.contains(request.id) }
    mutating func insert(_ request: NativeModelRequest) { ids.insert(request.id) }
    mutating func remove(_ request: NativeModelRequest) { ids.remove(request.id) }
    mutating func retain(_ requests: [NativeModelRequest]) { ids.formIntersection(requests.map(\.id)) }
}

@MainActor @Observable final class ModelDecisionState {
    private weak var host: NativeHostStore?
    private(set) var sending = ModelRequestIDs()
    private(set) var unconfirmed = ModelRequestIDs()
    @ObservationIgnored private var postponed: [String: ModelPickerDraft] = [:]

    // Later, Escape and the backdrop all leave the host request untouched.
    // Revalidate each local choice against the current account and assignment.
    func draft(for review: ModelReview) -> ModelPickerDraft {
        guard var draft = postponed[review.id],
              draft.review.request.target.ownerID == review.request.target.ownerID,
              draft.review.request.target.belongsToAssignment(review.request.target)
        else { return ModelPickerDraft(review) }
        draft.reconcile(review)
        return draft
    }

    func postpone(_ draft: ModelPickerDraft) {
        if case .closed = status(for: draft.review) { return }
        postponed[draft.review.id] = draft
    }

    func bind(_ host: NativeHostStore) {
        if self.host !== host { postponed.removeAll() }
        self.host = host
        host.addObserver { [weak self, weak host] snapshot in
            guard let self, self.host === host, host?.isReady == true else { return }
            if !self.unconfirmed.isEmpty { self.unconfirmed.retain(snapshot.modelRequests) }
            if !self.postponed.isEmpty {
                let pending = Set(snapshot.modelRequests.map(\.id))
                self.postponed = self.postponed.filter { pending.contains($0.key) }
            }
        }
    }

    // Older workspaces could archive the coordinator of a pending batch.
    // Restoring the entry is a separate action, never a model decision.
    func archivedParent(for request: NativeModelRequest) -> NativeAgent? {
        guard let snapshot = host?.snapshot, snapshot.ownerID == request.target.ownerID,
              snapshot.modelRequests.filter({ $0.id == request.id }) == [request],
              let parent = snapshot.agents.first(where: { $0.target == request.target }),
              parent.archived, parent.state != "retired", parent.target.taskID != "main" else { return nil }
        return parent
    }

    func restoreParent(for request: NativeModelRequest) async -> String? {
        guard let host, await host.readySnapshot(for: request.target) != nil,
              let parent = archivedParent(for: request),
              !sending.contains(request) else { return "Check the latest request in Inbox." }
        sending.insert(request)
        defer { sending.remove(request) }
        do {
            let receipt = try await AgentAction.open.perform(on: parent.target, host: host, id: UUID().uuidString)
            guard receipt.status == "saved", host.isReady,
                  host.snapshot?.agents.contains(where: { $0.target == parent.target && !$0.archived }) == true else {
                return "Restore unconfirmed. Check the agent in Tasks before trying again."
            }
            return nil
        } catch {
            return MutationOutcome.afterDispatch(error) == .uncertain
                ? "Restore unconfirmed. Check the agent in Tasks before trying again."
                : "Couldn’t restore this entry. Check the latest assignment in Tasks."
        }
    }

    func status(for review: ModelReview) -> ModelRequestStatus {
        guard let host, host.hasLiveSnapshot, let snapshot = host.snapshot else { return .waiting }
        guard let request = snapshot.modelRequests.first(where: { $0.id == review.id }) else {
            return .resolved(review, in: snapshot)
        }
        let old = review.request.target
        guard request.target.homeID == old.homeID, request.target.conversationID == old.conversationID,
              request.target.taskID == old.taskID, let current = ModelReview(request, in: snapshot) else {
            return .closed("This request was replaced.")
        }
        return .open(current)
    }

    var offline: Bool { host?.hasLiveSnapshot != true }

    func isCurrent(_ review: ModelReview) -> Bool {
        guard case .open(let current) = status(for: review) else { return false }
        return current.sameAuthority(as: review)
    }

    func reconcile(_ review: ModelReview) async {
        await host?.refresh()
        if host?.isReady == true, case .open = status(for: review) { unconfirmed.remove(review.request) }
    }

    func send(_ review: ModelReview, choices: [ModelResponse.Choice], cancel: Bool) async -> Bool {
        let request = review.request
        guard let host, isCurrent(review), !unconfirmed.contains(request), !sending.contains(request),
              review.permits(choices), let response = ModelResponse(request, choices: choices, cancel: cancel)
        else { return false }
        sending.insert(request)
        defer { sending.remove(request) }
        guard await host.readySnapshot(for: request.target) != nil,
              isCurrent(review), !unconfirmed.contains(request) else { return false }
        do {
            let receipt: NativeReceipt = try await host.request("choose_models", response)
            if host.hasLiveSnapshot, let snapshot = host.snapshot,
               review.confirms(receipt, in: snapshot) { return true }
        } catch let error as NativeHostError where ["stale_target", "blocked"].contains(error.code) {
            // These are explicit rejections. The store already refreshes stale targets.
            if error.code == "blocked" { await host.refresh() }
            return false
        } catch {
            // Never relay provider diagnostics or raw transport text into the decision.
            await host.refresh()
        }
        if case .closed = status(for: review) { return false }
        unconfirmed.insert(request)
        return false
    }
}
