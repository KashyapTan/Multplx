import Foundation

extension Workspace {
    /// Load directory metadata only as far as necessary for a reviewed result.
    /// This keeps the usual owner, draft, write and receipt guards intact.
    func openSearchHit(_ hit: WorkspaceSearchHit, from source: NativeTarget, query: String) async throws {
        let presentation = finderID
        func active() -> Bool { findingAgent && sheet == nil && finderID == presentation && !Task.isCancelled }
        guard !demo, active(), searchDestination?.finder != presentation,
              let state = await host.readySnapshot(for: source), state.main?.target == source,
              state.workspaceSessionID == source.conversationID, state.validSessionDirectory,
              active() else { throw NativeHostError.stale }
        searchDestination = (presentation, hit.sessionID)
        defer { if searchDestination?.finder == presentation { searchDestination = nil } }
        if hit.sessionID != state.workspaceSessionID {
            var pages = WorkspaceSessionPages()
            while !state.workspaceSessions.contains(where: { $0.id == hit.sessionID }),
                  !pages.older(in: state).contains(where: { $0.id == hit.sessionID }) {
                guard active(), pages.hasMore(in: state) else { throw NativeHostError.stale }
                pages = try await pages.loadingEarlier(host: host, reviewed: state)
            }
            guard active(),
                  let intent = WorkspaceSessionIntent(from: state, selecting: hit.sessionID, pages: pages)
            else { throw NativeHostError.stale }
            try await chat.workspaceSelection.perform(intent, host: host, chat: chat, stillWanted: active)
        }
        guard active(), let arrived = host.snapshot,
              arrived.homeID == state.homeID, arrived.ownerID == state.ownerID,
              arrived.workspaceSessionID == hit.sessionID, let main = arrived.main?.target
        else { throw NativeHostError.stale }
        let page = try await WorkspaceSearchPage.read(host: host, target: main, query: query,
                                                       limit: 1, selecting: hit)
        guard active() else { throw NativeHostError.stale }
        if page.cursor > (host.snapshot?.cursor ?? 0) { await host.refresh() }
        guard let detail = page.selected, detail.hit == hit, page.rows.isEmpty,
              detail.target.conversationID == hit.conversationID, detail.text.contains(hit.matched),
              let current = await host.readySnapshot(for: detail.target),
              current.main?.target == main, current.cursor >= page.cursor,
              current.workspaceSessionID == hit.sessionID, current.homeID == state.homeID,
              displayedSessionID == hit.sessionID, active(), !store.isStale,
              let agent = current.agents.first(where: { $0.target == detail.target }),
              chat.agent(for: detail.target) == agent else { throw NativeHostError.stale }

        var anchor: ResumePointsVisit?
        if hit.kind == "message" {
            var originals = agent.messages.filter { $0.id == hit.sourceID }
            for item in agent.queue where item.clientMessageID == hit.sourceID {
                guard item.routed == false, let id = item.clientMessageID else { throw NativeHostError.stale }
                originals.append(NativeMessage(id: id, role: "user", text: item.text, status: item.held ? "held" : "queued"))
            }
            // A row absent only because of clipping opens as read-only detail.
            if !originals.isEmpty || !agent.historyTruncated {
                let transcript = chat.transcript(for: agent)
                guard originals.count == 1, let original = originals.first,
                      original.id.utf8.elementsEqual(hit.sourceID.utf8),
                      original.role == "user" || original.role == "assistant",
                      detail.truncated ? original.text.contains(hit.matched) : original.text == detail.text,
                      transcript.hasUniqueAnchor(hit.sourceID, role: original.role == "user" ? .user : .assistant)
                else { throw NativeHostError.stale }
                anchor = ResumePointsVisit(id: ResumePoint.key(agent, in: current), message: hit.sourceID, source: .result)
            }
        }
        guard showAgent(agent.target), let selection = sheet?.agent else { throw NativeHostError.stale }
        switch hit.kind {
        case "session", "agent": break
        case "message" where anchor != nil:
            selection.resumeVisit = anchor
        default:
            selection.searchDetail = detail
            selection.workspaceTab = detail.tab
        }
        findingAgent = false
    }
}

extension WorkspaceSearchDetail {
    var tab: AgentWorkspaceTab {
        switch hit.kind {
        case "message": .transcript
        case "task", "task_id": .task
        default: .timeline
        }
    }
}

extension Array where Element == ChatMessage {
    // Assistant answers with activity use the group's scroll ID. A colliding
    // activity or delivery ID must never redirect to a different row.
    func hasUniqueAnchor(_ id: String, role: ChatMessage.Role) -> Bool {
        let rows = filter { $0.id == id }
        guard rows.count == 1, let row = rows.first, row.role == role else { return false }
        let anchor = ChatMessageGroup(first: row).id
        return lazy.filter { ChatMessageGroup(first: $0).id == anchor }.prefix(2).count == 1
    }
}
