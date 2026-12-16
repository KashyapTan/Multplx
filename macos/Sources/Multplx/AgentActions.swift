import CryptoKit
import Foundation

/// The decision and the provider's permission prompt are different protocols.
/// The latter can never be settled by free text.
@MainActor enum AgentAnswers {
    struct Answer: Encodable, Sendable {
        let target: NativeTarget
        let questionID: String
        let text: String
    }

    static func payload(_ question: NativeQuestion, text: String, in snapshot: NativeHostSnapshot) throws -> Answer {
        let target = question.target
        guard question.kind == "question", question.status == "pending",
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !question.id.isEmpty, !snapshot.readOnly, target.ownerID == snapshot.ownerID,
              let current = snapshot.agents.first(where: { $0.target == target }), current.allowsConversation,
              snapshot.questions.filter({ $0.target == target && $0.id == question.id }) == [question] else {
            throw WorkspaceFailure("This question has changed or closed. Check delivery before answering.")
        }
        return Answer(target: target, questionID: question.id, text: text)
    }

    static func submit(_ question: NativeQuestion, text: String, host: NativeHostStore) async throws -> NativeReceipt {
        guard host.isReady, let snapshot = host.snapshot else { throw host.problem ?? NativeHostError.stale }
        let answer = try payload(question, text: text, in: snapshot)
        // One immutable answer intent has one request ID, including when a
        // lost response leads to a deliberate retry from a different surface.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let digest = SHA256.hash(data: try encoder.encode(answer))
        let id = digest.map { String(format: "%02x", $0) }.joined()
        let receipt: NativeReceipt = try await host.request("answer", answer, id: id)
        switch receipt.status {
        case "saved", "sent", "acknowledged", "answered", "queued":
            return receipt
        case "failed", "cancelled":
            throw ChatFailure.unavailable(receipt.message.isEmpty ? "The answer was rejected." : receipt.message)
        default:
            throw ChatFailure.uncertain("Answer delivery is unconfirmed. Check delivery before continuing.")
        }
    }
}

extension Workspace {
    func answer(_ item: PortfolioAttention, _ text: String) async throws {
        guard !demo, item.kind == .question, let question = item.nativeQuestion,
              question.text == item.text, item.decision?.id == question.id,
              item.decision?.briefRevision == Int(exactly: question.target.revision),
              let current = store.snapshot?.attention.first(where: { $0.id == item.id && $0.taskKey == item.taskKey }),
              current.nativeQuestion == question, current.decision?.isOpen == true else {
            throw WorkspaceFailure("This question is no longer open for the selected assignment.")
        }
        _ = try await AgentAnswers.submit(question, text: text, host: host)
    }
}

/// Capture the displayed identity before a delayed confirmation. Only the
/// host's private account binding and exact recipient go over the wire.
struct AgentResume: Encodable, Equatable, Sendable {
    let target: NativeTarget
    private let account, version: String?
    private let provider: String
    let review: String?
    private enum CodingKeys: String, CodingKey { case target, account }

    init?(_ target: NativeTarget, in snapshot: NativeHostSnapshot?) {
        guard let snapshot, let agent = snapshot.agents.first(where: { $0.target == target }),
              agent.canResumeQueue, !agent.archived else { return nil }
        let matches = snapshot.providers.filter { $0.id == agent.provider }
        guard matches.count <= 1 else { return nil }
        let info = matches.first
        let verified = ProviderAccount(info)
        let needsReview = agent.reason == "Review the connected account before resuming saved work."
        if needsReview || !agent.queue.isEmpty {
            guard verified.status == .connected, info?.denialExpiry() == nil,
                  agent.reason != "Reconnect the original provider account to resume saved work.",
                  agent.reason != "Connect a verified provider before resuming saved work." else { return nil }
        }
        self.target = target
        account = verified.status == .connected ? info?.account : nil
        version = verified.version
        provider = agent.provider
        review = needsReview ? "Resume saved work with \(agent.provider.capitalized) · \(verified.display)?" : nil
    }
}

enum AgentAction: String, CaseIterable, Identifiable {
    case stop, resume, cancel, archive, open, retire
    case endSession = "end_session"
    var id: Self { self }
    var title: String {
        switch self {
        case .stop: "Stop turn"
        case .endSession: "End session"
        case .resume: "Resume saved work"
        case .cancel: "Cancel assignment"
        case .archive: "Archive entry"
        case .open: "Restore entry"
        case .retire: "Retire agent"
        }
    }
    var detail: String {
        switch self {
        case .endSession: "End this session without starting a replacement. Keep the conversation and pause its queue until you explicitly resume it."
        case .stop: "Stop this turn and pause queued messages. No replacement will start."
        case .resume: "Resume this conversation’s saved queue in order. Held edits will stay on hold."
        case .cancel: "Cancel this assignment. Its history stays available."
        case .archive: "Move this entry to history. Archiving keeps the saved conversation."
        case .open: "Return this entry to the workspace without starting another turn."
        case .retire: "Permanently end follow-ups. Multplx moves an unchanged and unused managed checkout to a recovery folder. All files stay on disk. Find the folder in Review work. Branches and conversation history stay available."
        }
    }

    static func available(for target: NativeTarget, in snapshot: NativeHostSnapshot) -> [Self] {
        guard !snapshot.readOnly, target.ownerID == snapshot.ownerID,
              let agent = snapshot.agents.first(where: { $0.target == target }) else { return [] }
        let worker = target.taskID != "main"
        if agent.archived { return worker && agent.state != "retired" ? [.open] : [] }
        guard agent.allowsConversation || agent.state == "cancelled" else { return [] }
        if target.turnID != nil || agent.state == "starting" {
            return ["starting", "busy", "blocked"].contains(agent.state) ? [.stop] : []
        }
        guard agent.state != "busy" else { return [] }
        let pending = snapshot.questions.contains { $0.target == target && $0.status == "pending" }
        let child = snapshot.agents.contains {
            $0.parentID == target.conversationID && !["completed", "cancelled", "retired"].contains($0.state)
        }
        var actions = [Self]()
        if agent.canResumeQueue && !pending { actions.append(.resume) }
        guard !pending else { return actions }
        if !agent.queue.isEmpty {
            // Only the host knows whether an unheld item is a routed assignment
            // or a user draft. Cancel never requests deletion of any item.
            if worker, ["blocked", "interrupted"].contains(agent.state), !agent.queue.contains(where: \.held) {
                actions.append(.cancel)
            }
            return actions
        }
        if ["idle", "interrupted", "completed"].contains(agent.state), target.sessionID?.isEmpty == false,
           !target.executionID.hasPrefix("ended:") {
            actions.append(.endSession)
        }
        guard worker else { return actions }
        if ["completed", "failed", "cancelled"].contains(agent.state) {
            actions.append(.archive)
            if !child { actions.append(.retire) }
        } else { actions.append(.cancel) }
        return actions
    }

    @MainActor
    func perform(on target: NativeTarget, host: NativeHostStore, id: String,
                 reviewed: AgentResume? = nil) async throws -> NativeReceipt {
        guard host.isReady, let snapshot = host.snapshot,
              Self.available(for: target, in: snapshot).contains(self) else { throw NativeHostError.stale }
        if self == .resume {
            guard let current = AgentResume(target, in: snapshot),
                  reviewed == current || (reviewed == nil && current.review == nil) else {
                throw NativeHostError.stale
            }
            return try await host.request(rawValue, current, id: id)
        }
        return try await host.request(rawValue, NativeTargetPayload(target: target), id: id)
    }
}

/// Older cancelled assignments can still contain unsent input. Allow only
/// removal of the single reviewed token. The host excludes routed records.
struct CancelledQueueDiscard: Identifiable, Sendable {
    let id = UUID().uuidString
    let target: NativeTarget
    let item: NativeQueueItem

    func available(in snapshot: NativeHostSnapshot?) -> Bool {
        guard let snapshot, !snapshot.readOnly, target.ownerID == snapshot.ownerID,
              target.turnID == nil, target.taskID != "main", !item.id.isEmpty,
              let agent = snapshot.agents.first(where: { $0.target == target }),
              agent.state == "cancelled", !agent.archived else { return false }
        return agent.queue.filter { $0.id == item.id } == [item]
    }

    @MainActor func perform(host: NativeHostStore) async throws {
        struct Payload: Encodable {
            let target: NativeTarget
            let itemID: String
        }
        guard host.isReady, available(in: host.snapshot) else { throw NativeHostError.stale }
        let receipt: NativeReceipt = try await host.request("delete", Payload(target: target, itemID: item.id), id: id)
        guard receipt.status == "saved", host.isReady,
              let current = host.snapshot?.agents.first(where: { $0.target == target }),
              current.state == "cancelled", !current.queue.contains(where: { $0.id == item.id }) else {
            throw WorkspaceFailure("Removal is unconfirmed. Check delivery before trying again.")
        }
    }
}
