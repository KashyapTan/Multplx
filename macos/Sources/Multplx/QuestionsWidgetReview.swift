import Foundation
import Observation

/// Retain the exact question and recipient displayed at selection time.
struct QuestionsWidgetItem: Identifiable, Equatable {
    let question: NativeQuestion
    let name: String
    let project: String?
    private let accountLabel: String?
    // Pin even the main conversation’s mutable project selection. Its value
    // invalidates a review on change but does not establish project ownership.
    private let reviewedProjectID: String?
    private let recipient: NativeEventFeed.Recipient

    var id: NativeQuestion.ChatIdentity { question.chatIdentity }
    var previewOrigin: String { origin(name, preview: true) }
    var title: String { origin(name, preview: false) }

    func origin(_ sender: String, preview: Bool) -> String {
        let project = project.flatMap { $0.isEmpty || $0 == name ? nil : $0 }
        if preview { return project.map { "From \(sender) in \($0)" } ?? "From \(sender)" }
        let scope = question.target.taskID == "main" ? "Workspace" : project
        return [sender, scope].compactMap { $0 }.joined(separator: " · ")
    }

    init?(_ question: NativeQuestion, in snapshot: NativeHostSnapshot) {
        guard question.kind == "question", snapshot.actionable(question),
              let agent = snapshot.agents.first(where: { $0.target == question.target }) else { return nil }
        let provider = snapshot.providers.first { $0.id == agent.provider }
        self.init(question, agent: agent, in: snapshot, project: agent.projectID.map(snapshot.decisionProjectLabel),
                  label: provider.flatMap(Self.verifiedLabel))
    }

    private init(_ question: NativeQuestion, agent: NativeAgent, in snapshot: NativeHostSnapshot,
                 project: String?, label: String?) {
        self.question = question
        recipient = NativeEventFeed.Recipient(agent: agent, snapshot: snapshot)
        name = agent.name
        reviewedProjectID = agent.projectID
        self.project = agent.target.taskID == "main" ? nil : project
        // A connected provider may belong to another account, even on an idle
        // conversation with an empty queue. Only the host can prove this match.
        accountLabel = agent.questionAccountMatches == true ? label : nil
    }

    private static func verifiedLabel(_ provider: NativeProviderInfo) -> String? {
        let account = ProviderAccount(provider)
        return account.status == .connected ? provider.id.capitalized + " · " + account.display : nil
    }

    static func open(in snapshot: NativeHostSnapshot?) -> [Self] {
        guard let snapshot else { return [] }
        let questions = snapshot.questions
        let pending = questions.filter { $0.kind == "question" && snapshot.pendingForCurrentOwner($0) }
        guard !pending.isEmpty else { return [] }

        // Local indexes only. Count collisions with *all* kinds and statuses,
        // including a closed question or permission using the same target and ID.
        let ids = Set(pending.map(\.id))
        var counts: [NativeQuestion.ChatIdentity: Int] = [:]
        for question in questions where ids.contains(question.id) {
            counts[question.chatIdentity, default: 0] += 1
        }
        let agents = snapshot.agents
        var positions: [String: Int] = [:]
        positions.reserveCapacity(agents.count)
        for index in agents.indices {
            guard positions.updateValue(index, forKey: agents[index].id) == nil else { return [] }
        }
        // Model validation and project name disambiguation are per provider
        // and project respectively, never repeated for each pending question.
        var labels: [String: String] = [:]
        for provider in snapshot.providers { labels[provider.id] = verifiedLabel(provider) }
        var projects: [String: String] = [:]
        for group in Dictionary(grouping: snapshot.projects, by: \.displayName).values {
            for project in group { projects[project.id] = project.decisionLabel(ambiguous: group.count > 1) }
        }
        return pending.compactMap { question in
            guard counts[question.chatIdentity] == 1,
                  let index = positions[question.target.conversationID],
                  agents[index].target == question.target, agents[index].allowsConversation,
                  question.answerBlocker(for: agents[index]) == nil else { return nil }
            let agent = agents[index]
            return Self(question, agent: agent, in: snapshot,
                        project: agent.projectID.map { projects[$0] ?? "Project unavailable" }, label: labels[agent.provider])
        }
    }

    func reviewedAccount(in snapshot: NativeHostSnapshot?) -> String? {
        guard let snapshot, snapshot.agents.first(where: { $0.target == question.target })?.questionAccountMatches == true,
              recipient == NativeEventFeed.Recipient(question.target, snapshot: snapshot) else { return nil }
        return accountLabel
    }

    @MainActor func canAnswer(via controller: ChatController) -> Bool {
        controller.isReady && canDisplayAnswer(via: controller)
            && controller.inboxDecisions.canRespond(question, via: controller)
    }

    @MainActor func canDisplayAnswer(via controller: ChatController) -> Bool {
        guard reviewedAccount(in: controller.snapshot) != nil,
              controller.canDisplayQueueManagement(question.target),
              controller.inboxDecisions.canDisplayResponse(question, via: controller),
              let live = controller.snapshot, let current = live.questions.first(where: { $0.chatIdentity == id }),
              Self(current, in: live) == self, current.text.utf8.elementsEqual(question.text.utf8),
              zip(current.choices, question.choices).allSatisfy({ $0.utf8.elementsEqual($1.utf8) }) else { return false }
        return true
    }
}

@MainActor @Observable final class QuestionsWidgetReview {
    typealias Item = QuestionsWidgetItem
    struct Result: Identifiable {
        let item: Item
        let message: String
        let accepted: Bool
        var id: NativeQuestion.ChatIdentity { item.id }
    }

    private(set) var selected: [Item] = []
    private(set) var results: [Result] = []
    private(set) var submitting = false
    private var stopped = false
    var draft = ""

    var resumeAction: String? {
        if submitting { return "Check submission" }
        if !draft.isEmpty { return "Continue draft" }
        if !selected.isEmpty { return "Review selection" }
        return results.isEmpty ? nil : "View last submission"
    }

    func toggle(_ item: Item) {
        guard !submitting else { return }
        if selected.contains(where: { $0.id == item.id }) {
            selected.removeAll { $0.id == item.id }
        } else {
            selected.append(item)
        }
    }

    /// Free-text prompts accept any reply. Multiple prompts with suggestions
    /// require an exact shared choice, even when options differ only in case.
    var sharedChoices: [String]? {
        let sets = selected.map(\.question.choices).filter { !$0.isEmpty }
        guard let first = sets.first else { return nil }
        return first.filter { choice in
            sets.dropFirst().allSatisfy { choices in choices.contains { $0.utf8.elementsEqual(choice.utf8) } }
        }
    }

    func ready(via controller: ChatController) -> Bool {
        controller.isReady && canDisplaySubmit(via: controller)
            && selected.allSatisfy { controller.inboxDecisions.canRespond($0.question, via: controller) }
    }

    func canDisplaySubmit(via controller: ChatController) -> Bool {
        guard !submitting, !selected.isEmpty,
              !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              selected.allSatisfy({ $0.canDisplayAnswer(via: controller) }) else { return false }
        if selected.count > 1, let sharedChoices {
            return sharedChoices.contains { $0.utf8.elementsEqual(draft.utf8) }
        }
        return true
    }

    func stopRemaining() { stopped = true }

    /// Validate synchronously at the click, then again for each individual
    /// request. Never wait for a stale recipient to become actionable again.
    @discardableResult
    func submit(via controller: ChatController) -> Task<Void, Never>? {
        guard ready(via: controller) else { return nil }
        let items = selected
        let text = draft
        submitting = true
        stopped = false
        results = []
        return Task {
            defer { submitting = false }
            for item in items {
                let result = await send(item, text: text, via: controller)
                results.append(result)
                if result.accepted { selected.removeAll { $0.id == item.id } }
            }
            if selected.isEmpty, text.utf8.elementsEqual(draft.utf8) { draft = "" }
        }
    }

    private func send(_ item: Item, text: String, via controller: ChatController) async -> Result {
        guard !stopped, !Task.isCancelled, item.canAnswer(via: controller) else {
            return Result(item: item, message: "Skipped. Review this recipient again.", accepted: false)
        }
        let decisions = controller.inboxDecisions
        if await decisions.submit(.answer(text), for: item.question, via: controller) {
            return Result(item: item, message: "Answer saved by the workspace.", accepted: true)
        }
        switch decisions.phase(item.question) {
        case .failed:
            return Result(item: item, message: "Answer not saved. Review the question and try again.", accepted: false)
        case .check, .sending, nil:
            return Result(item: item, message: "Delivery unconfirmed. Check Inbox before retrying.", accepted: false)
        }
    }
}
