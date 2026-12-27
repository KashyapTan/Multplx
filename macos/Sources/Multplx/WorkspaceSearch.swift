import Foundation
import Observation

/// A search page contains addresses and display text only. A scoped read in
/// the destination graph must verify the original record before navigation.
struct WorkspaceSearchHit: Codable, Equatable, Identifiable, Sendable {
    let id, sessionID, conversationID, sourceID: String
    let kind, speaker, agentName, sessionTitle: String
    let projectName: String?
    let timestampMs: UInt64?
    let prefix, matched, suffix: String

    enum CodingKeys: String, CodingKey {
        case id, sessionID = "session_id", conversationID = "conversation_id", sourceID = "source_id"
        case kind, speaker, agentName = "agent_name", sessionTitle = "session_title", projectName = "project_name"
        case timestampMs = "timestamp_ms", prefix, matched, suffix
    }

    // A confirmed send can leave the queue and enter its transcript
    // between two reads. The host binds the hit ID to the exact source and
    // content. A timestamp or session label can change during that move.
    fileprivate func sameSource(as prior: Self) -> Bool {
        id == prior.id && sourceID == prior.sourceID && conversationID == prior.conversationID
            && sessionID == prior.sessionID && kind == prior.kind && speaker == prior.speaker
            && prefix == prior.prefix && matched == prior.matched && suffix == prior.suffix
    }

    var valid: Bool {
        !id.isEmpty && !sessionID.isEmpty && !conversationID.isEmpty && !sourceID.isEmpty && !matched.isEmpty
            && !speaker.isEmpty && !agentName.isEmpty && !sessionTitle.isEmpty
    }
}

struct WorkspaceSearchDetail: Codable, Equatable, Sendable {
    let hit: WorkspaceSearchHit
    let target: NativeTarget
    let text: String
    let truncated: Bool
    var relatedText: String?

    enum CodingKeys: String, CodingKey {
        case hit, target, text, truncated, relatedText = "related_text"
    }
}

struct WorkspaceSearchPage: Codable, Sendable {
    let ownerID, homeID, workspaceSessionID: String
    let cursor: UInt64
    let rows: [WorkspaceSearchHit]
    let nextBefore: String?
    let partial: Bool
    let selected: WorkspaceSearchDetail?

    enum CodingKeys: String, CodingKey {
        case ownerID = "owner_id", homeID = "home_id", workspaceSessionID = "workspace_session_id"
        case cursor, rows, nextBefore = "next_before", partial, selected
    }

    private struct Pin: Encodable, Sendable {
        let id, conversationID, sourceID: String
    }

    private struct Request: Encodable, Sendable {
        let target: NativeTarget
        let query: String
        let limit: Int
        let before: String?
        let selected: Pin?
    }

    private struct Reply: Decodable, Sendable { let value: WorkspaceSearchPage }

    @MainActor static func read(host: NativeHostStore, target: NativeTarget, query: String, limit: Int,
                                before: String? = nil, selecting: WorkspaceSearchHit? = nil) async throws -> Self {
        guard host.hasLiveSnapshot, let source = host.snapshot, source.main?.target == target,
              source.workspaceSessionID == target.conversationID else { throw NativeHostError.stale }
        let pin = selecting.map { Pin(id: $0.id, conversationID: $0.conversationID, sourceID: $0.sourceID) }
        let request = Request(target: target, query: query, limit: limit, before: before, selected: pin)
        let reply: Reply = try await host.request("search_workspace", request, decodeInBackground: true)
        try Task.checkCancellation()
        let page = reply.value
        guard host.hasLiveSnapshot, let current = host.snapshot, current.main?.target == target,
              page.homeID == current.homeID, page.ownerID == current.ownerID,
              page.workspaceSessionID == current.workspaceSessionID, page.cursor >= source.cursor,
              page.rows.count <= limit, page.rows.allSatisfy(\.valid),
              page.nextBefore?.isEmpty != true, (page.selected == nil) == (selecting == nil)
        else { throw NativeHostError.stale }
        return page
    }
}

/// Lives only as long as the finder. Route changes and keystrokes invalidate
/// older requests, even if a cancelled host read finishes after the new one.
@MainActor @Observable final class WorkspaceSearch {
    private static let pageSize = 24
    private var request = UUID()
    private var source: NativeTarget?
    private var visited = Set<String>()
    private(set) var query = ""
    private(set) var rows: [WorkspaceSearchHit] = []
    private(set) var loading = false
    private(set) var opening = false
    private(set) var partial = false
    private(set) var more: String?
    private(set) var problem: String?
    private(set) var selectionNotice: String?

    func find(_ phrase: String, host: NativeHostStore?, debounce: Bool = true) async {
        guard !opening else { return }
        await replace(phrase, host: host, debounce: debounce)
    }

    private func replace(_ phrase: String, host: NativeHostStore?, debounce: Bool) async {
        selectionNotice = nil
        request = UUID()
        query = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        source = host?.snapshot?.main?.target
        rows = []
        visited = []
        partial = false
        problem = nil
        more = nil
        loading = false
        guard !query.isEmpty else { return }
        guard query.utf8.count <= 256, !query.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            problem = "Try a shorter, single-line search."
            return
        }
        guard let host, let source, host.hasLiveSnapshot, host.snapshot?.workspaceSessionID != nil else {
            problem = "Connect to your workspace to search saved sessions."
            return
        }
        let ticket = request
        loading = true
        if debounce { try? await Task.sleep(for: .milliseconds(180)) }
        guard ticket == request else { return }
        guard !Task.isCancelled else { loading = false; return }
        await load(host, source: source, ticket: ticket)
    }

    func next(_ host: NativeHostStore) async {
        guard let source, more != nil, !loading, !opening, problem == nil else { return }
        loading = true
        await load(host, source: source, ticket: request)
    }

    private func load(_ host: NativeHostStore, source: NativeTarget, ticket: UUID) async {
        defer { if request == ticket { loading = false } }
        var remaining = Self.pageSize
        do {
            repeat {
                let page = try await WorkspaceSearchPage.read(host: host, target: source,
                                                               query: query, limit: remaining, before: more)
                guard request == ticket else { return }
                let existing = Dictionary(uniqueKeysWithValues: rows.indices.map { (rows[$0].id, $0) })
                let validSources = page.rows.allSatisfy { hit in
                    guard let index = existing[hit.id] else { return true }
                    return hit.sameSource(as: rows[index])
                }
                guard validSources, Set(page.rows.map(\.id)).count == page.rows.count,
                      page.nextBefore.map({ visited.insert($0).inserted }) ?? true else {
                    throw NativeHostError.invalidFrame
                }
                for hit in page.rows {
                    if let index = existing[hit.id] {
                        rows[index] = hit
                    } else {
                        rows.append(hit)
                        remaining -= 1
                    }
                }
                partial = partial || page.partial
                more = page.nextBefore
                // A miss can span several bounded host reads. Never turn a
                // continuation into "no results" or require blind scrolling.
            } while more != nil && remaining > 0
        } catch {
            guard request == ticket, !Task.isCancelled else { return }
            problem = rows.isEmpty ? "Couldn’t search saved sessions." : "Some results may be missing."
        }
    }

    func open(_ hit: WorkspaceSearchHit, in workspace: Workspace) async {
        guard !opening, let source, rows.contains(hit), workspace.findingAgent else { return }
        let presentation = workspace.finderID
        opening = true
        defer { opening = false }
        do {
            try await workspace.openSearchHit(hit, from: source, query: query)
        } catch {
            guard workspace.findingAgent, workspace.finderID == presentation else { return }
            if workspace.host.snapshot?.main?.target != source {
                // A confirmed switch precedes the exact read. If that read
                // fails, never leave the list bound to the previous target.
                guard let current = workspace.host.snapshot?.main?.target,
                      current.homeID == source.homeID, current.ownerID == source.ownerID else {
                    self.source = nil
                    rows = []
                    more = nil
                    problem = "The workspace changed. Search again."
                    return
                }
                await replace(query, host: workspace.host, debounce: false)
                selectionNotice = current.conversationID == source.conversationID
                    ? "This result changed." : "Switched sessions. This result is unavailable."
            } else {
                problem = (error as? ChatFailure)?.localizedDescription ?? "This result changed. Search again."
            }
        }
    }
}
