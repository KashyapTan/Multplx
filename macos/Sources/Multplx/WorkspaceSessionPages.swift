import Foundation

/// Additional rows are view state. A page never adds targets to a snapshot
/// and can only be selected from the graph and directory that requested it.
struct WorkspaceSessionPages {
    private struct Request: Encodable, Sendable {
        let target: NativeTarget
        let before: String
    }

    struct Page: Codable, Sendable {
        let ownerID, workspaceSessionID: String
        let cursor: UInt64
        let workspaceSessions: [NativeWorkspaceSession]
        let workspaceSessionsBefore: String?

        enum CodingKeys: String, CodingKey {
            case ownerID = "owner_id", workspaceSessionID = "workspace_session_id", cursor
            case workspaceSessions = "workspace_sessions", workspaceSessionsBefore = "workspace_sessions_before"
        }
    }

    private struct Reply: Decodable, Sendable { let value: Page }

    private struct Scope: Equatable {
        let owner, home, session, anchor: String
        let firstPage: [String]

        init?(_ snapshot: NativeHostSnapshot) {
            guard let session = snapshot.workspaceSessionID, let anchor = snapshot.workspaceSessionsBefore else { return nil }
            owner = snapshot.ownerID
            home = snapshot.homeID
            self.session = session
            self.anchor = anchor
            firstPage = snapshot.workspaceSessions.map(\.id)
        }
    }

    private var scope: Scope?
    private var rows = [NativeWorkspaceSession]()
    private var visited = Set<String>()
    private var next: String?

    var loadedCount: Int { visited.count }

    func older(in snapshot: NativeHostSnapshot) -> [NativeWorkspaceSession] {
        scope == Scope(snapshot) ? rows : []
    }

    func hasMore(in snapshot: NativeHostSnapshot) -> Bool {
        scope == Scope(snapshot) ? next != nil : snapshot.workspaceSessionsBefore != nil
    }

    @MainActor
    func loadingEarlier(host: NativeHostStore, reviewed: NativeHostSnapshot) async throws -> Self {
        guard let target = reviewed.main?.target, let expected = Scope(reviewed),
              let source = await host.readySnapshot(for: target), Scope(source) == expected else {
            throw NativeHostError.stale
        }
        var result = self
        if result.scope != expected {
            result = Self()
            result.scope = expected
            result.next = expected.anchor
        }
        guard let token = result.next, result.visited.insert(token).inserted else { throw NativeHostError.stale }
        let reply: Reply = try await host.request("read_workspace_sessions", Request(target: target, before: token),
                                                  decodeInBackground: true)
        try Task.checkCancellation()
        let page = reply.value
        if page.cursor > (host.snapshot?.cursor ?? 0) { await host.refresh() }
        guard host.isReady, let current = host.snapshot, current.main?.target == target,
              Scope(current) == expected, page.ownerID == expected.owner,
              page.workspaceSessionID == expected.session, page.cursor == current.cursor,
              page.cursor >= source.cursor else { throw NativeHostError.stale }
        let ids = Set(page.workspaceSessions.map(\.id))
        guard !ids.isEmpty, !ids.contains(""), ids.count == page.workspaceSessions.count,
              ids.isDisjoint(with: expected.firstPage), ids.isDisjoint(with: result.rows.map(\.id)),
              page.workspaceSessionsBefore.map({ !$0.isEmpty && !result.visited.contains($0) }) ?? true
        else { throw NativeHostError.invalidFrame }
        result.rows += page.workspaceSessions
        result.next = page.workspaceSessionsBefore
        return result
    }
}
