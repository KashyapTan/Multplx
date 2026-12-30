import Foundation

/// Display metadata and a host-issued address. Never include the label,
/// transcript, or a source target in a send or an edit.
struct ChatReference: Codable, Equatable, Identifiable, Sendable {
    static let limit = 4
    let id, name, role, sessionTitle, state: String
    let updatedAtMs: UInt64
    let currentSession: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, role, state, sessionTitle = "session_title"
        case updatedAtMs = "updated_at_ms", currentSession = "current_session"
    }

    var valid: Bool {
        !id.isEmpty && !name.isEmpty && !sessionTitle.isEmpty && !role.isEmpty && !state.isEmpty
    }

    func matches(_ query: String) -> Bool {
        name.localizedCaseInsensitiveContains(query) || sessionTitle.localizedCaseInsensitiveContains(query)
    }

    static func validate(_ references: [Self], for recipient: NativeAgent) throws {
        guard references.count <= limit, Set(references.map(\.id)).count == references.count,
              references.allSatisfy({ $0.valid && $0.id != recipient.chatReference?.id }) else {
            throw ChatFailure.unavailable("Choose up to four distinct chats other than this conversation.")
        }
    }
}

extension NativeAgent {
    func references(for id: String?) -> [ChatReference] {
        id.flatMap { chatReferences?[$0] } ?? []
    }
}

/// These results are only for the editor that requested them. They never
/// extend the selected session's list of writable agents.
struct ChatReferencePage: Decodable, Sendable {
    let ownerID, workspaceSessionID: String
    let cursor: UInt64
    let rows: [ChatReference]
    let before: String?

    enum CodingKeys: String, CodingKey {
        case ownerID = "owner_id", workspaceSessionID = "workspace_session_id"
        case cursor, rows = "chat_references", before
    }

    struct Search: Equatable {
        let target: NativeTarget
        let session: String
        let permission: String?
        let context: LibraryContext
        let token: ComposerToken?
        let query: String
        let anchors: [String]
        // A first answer may arrive before its transcript can be shared.
        // Refresh when verification finishes, including in earlier sessions,
        // without restarting the query on every streamed token.
        private let available: Set<String>
        private let backgroundActive: UInt64?

        @MainActor init?(host: NativeHostStore?, agent: NativeAgent?, token: ComposerToken?, anchors: [String],
                         filter: String? = nil) {
            guard token?.marker == "@" || (token == nil && filter != nil),
                  let query = token?.query ?? filter, query.utf8.count <= 256,
                  let host, host.hasLiveSnapshot, let state = host.snapshot,
                  let session = state.workspaceSessionID, !state.readOnly, let agent, !agent.archived,
                  agent.reportingBlocker == nil, state.composerRecipients.contains(where: {
                      $0.target == agent.target && $0.preferences?.permission == agent.preferences?.permission
                          && !$0.archived && $0.reportingBlocker == nil
                  }) else { return nil }
            target = agent.target
            self.session = session
            permission = agent.preferences?.permission
            context = LibraryContext(host)
            self.token = token
            self.query = query
            self.anchors = anchors
            available = Set(state.agents.compactMap(\.chatReference?.id))
            backgroundActive = state.workspaceBackgroundActiveCount
        }
    }

    private struct Request: Encodable, Sendable {
        let target: NativeTarget
        let draft: Bool?
        let query: String
        let before: String?
        let limit = 5
    }

    private struct Reply: Decodable, Sendable { let value: ChatReferencePage }

    @MainActor static func read(_ search: Search, host: NativeHostStore, agent: NativeAgent) async throws -> Self {
        func current() -> Bool {
            Search(host: host, agent: agent, token: search.token, anchors: search.anchors,
                   filter: search.token == nil ? search.query : nil) == search
        }
        guard current(), let source = host.snapshot else { throw NativeHostError.stale }
        // The main target may read reference metadata for an unsent editor,
        // including the main chat itself. The actual Send rechecks each ID.
        let preview = source.threadPreviews.contains { $0.target == search.target }
        guard let destination = preview ? source.main?.target : search.target else { throw NativeHostError.stale }
        let request = Request(target: destination, draft: preview ? true : nil,
                              query: search.query, before: search.anchors.last)
        let reply: Reply = try await host.request("search_chat_references", request, decodeInBackground: true)
        try Task.checkCancellation()
        let page = reply.value
        guard current(), page.ownerID == source.ownerID, page.workspaceSessionID == search.session,
              page.cursor >= source.cursor, page.rows.count <= request.limit,
              page.rows.allSatisfy({ $0.valid && $0.id != agent.chatReference?.id }),
              Set(page.rows.map(\.id)).count == page.rows.count,
              page.before.map({ !$0.isEmpty && !search.anchors.contains($0) && !page.rows.isEmpty }) ?? true
        else { throw NativeHostError.stale }
        return page
    }
}
