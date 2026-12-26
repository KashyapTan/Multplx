import Foundation
import Observation

extension NativeProject {
    func decisionLabel(ambiguous: Bool) -> String {
        ambiguous ? WorkspaceLocation.distinguish(displayName, id: id) : displayName
    }
}

extension NativeHostSnapshot {
    /// Project names are mutable and can be duplicated. Use the stored ID for
    /// comparisons and derive a short reference for ambiguous names.
    func decisionProjectLabel(_ id: String) -> String {
        guard let project = projects.first(where: { $0.id == id }) else { return "Project unavailable" }
        let duplicate = projects.contains { $0.id != id && $0.displayName == project.displayName }
        return project.decisionLabel(ambiguous: duplicate)
    }

    func answeredCount(projectID: String?) -> Int {
        questions.filter { question in
            guard question.kind == "question", question.status == "answered" else { return false }
            guard let projectID else { return true }
            // Main's selected project can change after a question is asked.
            let target = question.target
            guard target.taskID != "main" else { return false }
            return agents.contains {
                $0.id == target.conversationID && $0.target.taskID == target.taskID
                    && $0.target.homeID == target.homeID && $0.projectID == projectID
            }
        }.count
    }
}

/// Human-facing names only. The internal keys still identify the exact
/// conversation, question and assignment for every action.
struct DecisionRecipientNames {
    private var numbers = [String: Int]()
    private var prompts = [NativeQuestion.ChatIdentity: Int]()

    init(in snapshot: NativeHostSnapshot?, questions: [QuestionsWidgetItem] = []) {
        var senders = [String: String]()
        for agent in snapshot?.agents ?? [] {
            senders[agent.id] = Self.label(agent.name, target: agent.target)
        }
        for item in questions {
            let target = item.question.target
            senders[target.conversationID] = Self.label(item.name, target: target)
        }
        for group in Dictionary(grouping: senders, by: { $0.value.lowercased() }).values where group.count > 1 {
            for (index, sender) in group.sorted(by: { $0.key < $1.key }).enumerated() {
                numbers[sender.key] = index + 1
            }
        }
        // Include pinned selections and results so that sorting by focus or
        // accepting one response does not renumber the other questions.
        var seen = Set<NativeQuestion.ChatIdentity>()
        let ids = questions.map(\.id).filter { seen.insert($0).inserted }
        for group in Dictionary(grouping: ids, by: { $0.target.conversationID }).values where group.count > 1 {
            // A replacement assignment can reuse a question ID still in
            // the previous submission. Break ties by the pinned assignment.
            let ordered = group.sorted {
                ($0.id, $0.target.epoch, $0.target.generation, $0.target.revision) <
                    ($1.id, $1.target.epoch, $1.target.generation, $1.target.revision)
            }
            for (index, id) in ordered.enumerated() {
                prompts[id] = index + 1
            }
        }
    }

    private static func label(_ name: String, target: NativeTarget) -> String {
        if name.isEmpty || name == target.conversationID || name == target.taskID {
            return target.taskID == "main" ? "Main" : "Agent"
        }
        return name
    }

    func name(_ name: String, target: NativeTarget) -> String {
        let label = Self.label(name, target: target)
        guard let number = numbers[target.conversationID] else { return label }
        return "\(label) \(number)"
    }

    func title(_ item: QuestionsWidgetItem, preview: Bool = false) -> String {
        let sender = name(item.name, target: item.question.target)
        let base = item.origin(sender, preview: preview)
        guard let number = prompts[item.id] else { return base }
        return "\(base) · Question \(number)"
    }
}

extension NativeDecision {
    /// Only the recorded human text identifies the decision. The worker’s
    /// reply, suggested options and receipt status remain separate details.
    var previewAnswer: String { "“\(decision.text)”" }

    /// A correlated reply may arrive before the submission receipt.
    var historyStage: String {
        if reply != nil { return "Reply received" }
        let stage = submitted ? "Provider started the message" : "Answer saved locally"
        return question.status == "superseded" ? stage + " for an earlier assignment" : stage
    }

    fileprivate var historyIDs: [String] {
        [question.id, decision.id, reply?.id].compactMap { $0 }
    }

    func historySource(in snapshot: NativeHostSnapshot?, names: DecisionRecipientNames? = nil) -> String {
        let target = question.origin
        let source = question.source(in: snapshot)?.name ?? taskName
        let sender = (names ?? DecisionRecipientNames(in: snapshot)).name(source, target: target)
        let project = target.taskID == "main" ? "Workspace" :
            projectID.map { snapshot?.decisionProjectLabel($0) ?? "Project unavailable" }
        return [sender, project].compactMap { $0 }.joined(separator: " · ")
    }

    func historyTitle(in snapshot: NativeHostSnapshot, names: DecisionRecipientNames) -> String {
        let source = historySource(in: snapshot, names: names)
        guard !taskName.isEmpty, taskName != question.origin.taskID, taskName != question.origin.conversationID,
              let agent = question.source(in: snapshot),
              taskName.caseInsensitiveCompare(agent.name) != .orderedSame else { return source }
        return "\(taskName) · \(source)"
    }
}

extension NativeEvent {
    var historyTime: String {
        guard let timestampMs, timestampMs > 0, let inboxDate else { return "Time unavailable" }
        return inboxDate.formatted(date: .abbreviated, time: .shortened)
    }
}

/// A page cursor is valid only within one project and one workspace revision.
/// Keep verified rows visible on an earlier-page failure, with an explicit gap.
@MainActor @Observable final class DecisionHistoryWidgetFeed {
    struct Scope: Equatable {
        let target: NativeTarget
        let cursor: UInt64
        let projectID: String?

        func canDisplay(_ previous: Self?) -> Bool {
            guard let previous else { return false }
            return target == previous.target && projectID == previous.projectID
        }

        init?(_ snapshot: NativeHostSnapshot?, projectID: String?) {
            guard let snapshot, let target = snapshot.main?.target, !snapshot.readOnly else { return nil }
            self.target = target
            cursor = snapshot.cursor
            self.projectID = projectID
        }
    }

    private(set) var scope: Scope?
    private(set) var rows = [NativeDecision]()
    private(set) var next: String?
    private(set) var loading = false
    private(set) var loadingEarlier = false
    private(set) var problem: String?
    private var visited = Set<String>()
    private var operation = UUID()

    func read(_ scope: Scope?, earlier: Bool,
              fetch: @MainActor (String?) async throws -> NativeDecisionPage) async {
        let token = UUID()
        operation = token
        let append = earlier && self.scope == scope && next != nil
        // A new cursor invalidates pagination, not the visible page. Keep
        // verified rows in place until their replacement arrives atomically.
        if scope?.canDisplay(self.scope) != true {
            rows = []
            visited = []
            next = nil
            self.scope = nil
            problem = nil
        }
        guard let scope, !Task.isCancelled else {
            loading = false
            loadingEarlier = false
            return
        }
        loading = true
        loadingEarlier = append
        defer {
            if operation == token {
                loading = false
                loadingEarlier = false
            }
        }
        do {
            let page = try await fetch(append ? next : nil)
            guard operation == token, !Task.isCancelled else { return }
            // The host reader validates assignments and correlations within
            // each page. Verify continuity and uniqueness across pages too.
            let known = append ? Set(rows.flatMap(\.historyIDs)) : []
            guard page.cursor == scope.cursor, page.ownerID == scope.target.ownerID,
                  page.homeID == scope.target.homeID, page.projectID == scope.projectID,
                  !append || (page.nextBefore.map({ !visited.contains($0) }) ?? true),
                  page.rows.allSatisfy({ known.isDisjoint(with: $0.historyIDs) }) else {
                throw NativeHostError.invalidFrame
            }
            if !append {
                visited = []
                self.scope = scope
                if rows != page.rows { rows = page.rows }
            } else {
                rows += page.rows
            }
            problem = nil
            next = page.nextBefore
            if let next { visited.insert(next) }
        } catch {
            guard operation == token, !Task.isCancelled else { return }
            if error is CancellationError { return }
            if self.scope == nil { self.scope = scope }
            if append {
                problem = "History incomplete. Couldn’t verify earlier answers."
            } else if (error as? NativeHostError)?.code == "incomplete_history" {
                problem = "History incomplete. A linked decision record is missing."
            } else {
                problem = "Decision history unavailable."
            }
        }
    }
}
