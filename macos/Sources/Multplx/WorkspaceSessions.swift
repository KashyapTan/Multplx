import Foundation
import Observation

/// The host owns the selected graph and projects only that graph's agents, tasks,
/// Inbox and messages. The directory is metadata, never a source of write targets.
struct NativeWorkspaceSession: Codable, Identifiable, Equatable, Sendable {
    let id, title: String
    let updatedAtMs: UInt64
    let activeCount, pendingCount: UInt64

    enum CodingKeys: String, CodingKey {
        case id, title, updatedAtMs = "updated_at_ms"
        case activeCount = "active_count", pendingCount = "pending_count"
    }

    var label: String {
        let text = title.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return text.isEmpty ? "New session" : text
    }

    var activity: String? { Self.activity(activeCount: activeCount, pendingCount: pendingCount) }

    static func activity(activeCount: UInt64, pendingCount: UInt64) -> String? {
        var items: [String] = []
        if activeCount > 0 { items.append("\(activeCount) active") }
        if pendingCount > 0 { items.append(pendingCount == 1 ? "1 pending request" : "\(pendingCount) pending requests") }
        return items.isEmpty ? nil : items.joined(separator: " · ")
    }
}

extension NativeHostSnapshot {
    var validSessionDirectory: Bool {
        guard let id = workspaceSessionID else {
            return workspaceSessions.isEmpty && workspaceSessionsBefore == nil
                && workspaceBackgroundActiveCount == nil && workspaceBackgroundPendingCount == nil
        }
        if let before = workspaceSessionsBefore {
            guard !before.isEmpty, workspaceBackgroundActiveCount != nil,
                  workspaceBackgroundPendingCount != nil else { return false }
        }
        let ids = Set(workspaceSessions.map(\.id))
        return main?.id == id && !ids.contains("") && ids.contains(id) && ids.count == workspaceSessions.count
            && agents.allSatisfy { $0.id == id || !ids.contains($0.id) }
    }

    var otherSessionsNeedAttention: Bool {
        (workspaceBackgroundActiveCount ?? 0) > 0 || (workspaceBackgroundPendingCount ?? 0) > 0
            || workspaceSessions.contains { $0.id != workspaceSessionID && ($0.activeCount > 0 || $0.pendingCount > 0) }
    }

    var otherSessionSummaries: [String] {
        if workspaceSessionsBefore != nil,
           let summary = NativeWorkspaceSession.activity(activeCount: workspaceBackgroundActiveCount ?? 0,
                                                         pendingCount: workspaceBackgroundPendingCount ?? 0) {
            return ["Other sessions · " + summary]
        }
        return workspaceSessions.compactMap { session in
            guard session.id != workspaceSessionID, let activity = session.activity else { return nil }
            return session.label + " · " + activity
        }
    }

    /// Keep the original workspace's icon assignments on upgrade. A new,
    /// empty graph must never replace the old graph's stored ordering.
    func orbitDeckScope(home: String) -> String {
        guard let id = workspaceSessionID, id != "main" else { return home }
        return home + "\u{0}" + id
    }
}

struct WorkspaceSessionIntent: Encodable, Sendable {
    let target: NativeTarget
    let expectedWorkspaceSessionID: String
    let workspaceSessionID: String?

    private let pageAnchor: String?

    enum CodingKeys: String, CodingKey { case target, expectedWorkspaceSessionID, workspaceSessionID }

    init?(from snapshot: NativeHostSnapshot?, selecting destination: String? = nil,
          pages: WorkspaceSessionPages = WorkspaceSessionPages()) {
        guard let snapshot, !snapshot.readOnly, let main = snapshot.main, !main.archived,
              let source = snapshot.workspaceSessionID, snapshot.validSessionDirectory,
              source != destination else { return nil }
        if let destination, !snapshot.workspaceSessions.contains(where: { $0.id == destination }) {
            guard let anchor = snapshot.workspaceSessionsBefore,
                  pages.older(in: snapshot).contains(where: { $0.id == destination }) else { return nil }
            pageAnchor = anchor
        } else { pageAnchor = nil }
        target = main.target
        expectedWorkspaceSessionID = source
        workspaceSessionID = destination
    }

    func matches(_ snapshot: NativeHostSnapshot) -> Bool {
        guard snapshot.main?.target == target, snapshot.workspaceSessionID == expectedWorkspaceSessionID,
              snapshot.validSessionDirectory else { return false }
        guard let destination = workspaceSessionID else { return true }
        return snapshot.workspaceSessions.contains { $0.id == destination }
            || (pageAnchor != nil && pageAnchor == snapshot.workspaceSessionsBefore)
    }

    var operation: String { workspaceSessionID == nil ? "create_workspace_session" : "select_workspace_session" }
}

@MainActor @Observable final class WorkspaceSessionSelection {
    private(set) var switching = false

    /// A session command selects a graph. No provider reset, warm-up, resume,
    /// answer or Send is part of this operation, including after a lost receipt.
    func perform(_ intent: WorkspaceSessionIntent, host: NativeHostStore, chat: ChatController,
                 stillWanted: () -> Bool = { true }) async throws {
        guard !switching else { throw NativeHostError.unresolved }
        switching = true
        defer { switching = false }
        guard let before = await host.readySnapshot(for: intent.target),
              stillWanted(), chat.main?.target == intent.target, intent.matches(before)
        else { throw NativeHostError.stale }
        guard !chat.hasChatWrites else {
            throw ChatFailure.unavailable("Wait for the current chat action to finish, then try again.")
        }
        // An active provider turn can continue in the previous session. Only
        // local writes and drafts that have not been saved prevent leaving.
        guard chat.drafts.canLeaveAnswers(in: before) else {
            throw ChatFailure.unavailable("Check the unsaved answer in Inbox before changing sessions.")
        }
        for agent in before.chatAgents + before.threadPreviews where chat.drafts.hasInput(for: agent.target) {
            guard chat.drafts.canLeave(agent.target) else {
                throw ChatFailure.unavailable("Check the unsaved draft in \(agent.name) before changing sessions.")
            }
        }
        let receipt: NativeReceipt = try await host.request(intent.operation, intent)
        guard receipt.status == "saved" else { throw NativeHostError(code: receipt.status, message: receipt.message) }
        // The receipt names the minted or selected main conversation. A later
        // publication can overtake it. Never present another session as success.
        guard host.hasLiveSnapshot, let current = host.snapshot,
              current.ownerID == before.ownerID, current.homeID == before.homeID,
              current.cursor >= receipt.cursor, receipt.cursor > before.cursor,
              let selected = current.workspaceSessionID, selected == receipt.message,
              selected != intent.expectedWorkspaceSessionID,
              current.main?.target == chat.main?.target, current.validSessionDirectory,
              current.workspaceSessionsBefore != nil ||
                current.workspaceSessions.contains(where: { $0.id == intent.expectedWorkspaceSessionID }),
              intent.workspaceSessionID.map({ $0 == selected })
                  ?? !before.workspaceSessions.contains(where: { $0.id == selected })
        else {
            throw ChatFailure.uncertain("Session change unconfirmed. Check Chat history before trying again.")
        }
    }
}

extension Workspace {
    /// Called for every accepted projection, including a reconnect after a
    /// lost response or a selection made by another connected window.
    func reconcileWorkspaceSession(_ snapshot: NativeHostSnapshot) {
        // PortfolioStore observes first. If the new graph was rejected, clear
        // the displayed identity and restore its preferences only on recovery.
        let selectedRoot = snapshot.main?.id
        let current = store.snapshot?.primary?.nativeTarget?.conversationID == selectedRoot ? selectedRoot : nil
        guard displayedSessionID != current else { return }
        let previous = displayedSessionID
        displayedSessionID = current
        guard previous != nil else { return }
        // A rejected graph has no onSnapshot callback to replace old notices.
        if store.snapshot == nil { notices.update([]) }
        chatSelection = ChatSelection()
        selected = nil
        filter = TaskFilter()
        history = false
        // A search selection owns the transition through the receipt and
        // a second, scoped read of the exact source in the arriving graph.
        if current == nil || current != searchDestination?.session { findingAgent = false }
        navigationProblem = nil
        recenter()
        switch sheet {
        case .conversations, .newSession:
            // A local change waits for its own correlated receipt.
            if !chat.workspaceSelection.switching { sheet = nil }
        case .agent, .activity, .reviewGroup, .tasks:
            sheet = nil
        default: break
        }
    }
}
