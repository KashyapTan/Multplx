import Foundation
import Observation

/// A normalized reference and its latest source. Neither establishes GitHub
/// authorization, a checkout association, nor the current remote PR state.
struct SessionPullRequest: Codable, Hashable, Sendable {
    let pull: GitHubPull
    let conversationID: String
    let messageID: String?

    init(pull: GitHubPull, conversationID: String, messageID: String? = nil) {
        self.pull = pull
        self.conversationID = conversationID
        self.messageID = messageID
    }

    private enum CodingKeys: String, CodingKey {
        case url, conversationID = "conversation_id", messageID = "message_id"
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let url = try fields.decode(String.self, forKey: .url)
        guard url.utf8.count <= 512, let pull = GitHubPull(url), pull.url.absoluteString == url else {
            throw NativeHostError.invalidFrame
        }
        self.init(pull: pull, conversationID: try fields.decode(String.self, forKey: .conversationID),
                  messageID: try fields.decodeIfPresent(String.self, forKey: .messageID))
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(pull.url.absoluteString, forKey: .url)
        try fields.encode(conversationID, forKey: .conversationID)
        try fields.encodeIfPresent(messageID, forKey: .messageID)
    }
}

extension NativeHostSnapshot {
    var sessionPullRequestsTruncated: Bool { (sessionPullRequestCount ?? 0) > sessionPullRequests.count }

    var validSessionPullRequests: Bool {
        if let count = sessionPullRequestCount {
            guard count >= sessionPullRequests.count, let revision = sessionPullRequestRevision,
                  !revision.isEmpty, workspaceSessionID != nil else { return false }
        } else if sessionPullRequestRevision != nil { return false }
        guard !sessionPullRequests.isEmpty else { return true }
        let conversations = Set(agents.map(\.id))
        return Set(sessionPullRequests.map(\.pull)).count == sessionPullRequests.count
            && sessionPullRequests.allSatisfy { conversations.contains($0.conversationID) }
    }
}

extension NativeHostStore {
    var sessionPullRequests: [SessionPullRequest] {
        guard hasLiveSnapshot, let snapshot else { return [] }
        return pullRequestPages.rows(in: snapshot)
    }

    var sessionPullRequestsTruncated: Bool {
        guard hasLiveSnapshot, let snapshot else { return false }
        return (snapshot.sessionPullRequestCount ?? 0) > pullRequestPages.rows(in: snapshot).count
    }
}

/// Fetch the uncommon overflow from the local host only. The revision covers
/// the entire ordered list, so unrelated streaming events don't restart reads.
/// Never promote an earlier session's pages into another selected graph.
@MainActor @Observable final class SessionPullRequestPages {
    private struct Scope: Equatable {
        let home, owner, session, revision: String
        let count: Int

        init?(_ snapshot: NativeHostSnapshot) {
            guard snapshot.sessionPullRequestsTruncated, let count = snapshot.sessionPullRequestCount,
                  let session = snapshot.workspaceSessionID, let revision = snapshot.sessionPullRequestRevision
            else { return nil }
            home = snapshot.homeID
            owner = snapshot.ownerID
            self.session = session
            self.revision = revision
            self.count = count
        }
    }

    private struct Request: Encodable, Sendable {
        let target: NativeTarget
        let revision: String
        let offset: Int
    }

    private struct Reply: Decodable, Sendable {
        struct Page: Decodable, Sendable {
            let home_id, owner_id, workspace_session_id, revision: String
            let offset, count: Int
            let rows: [SessionPullRequest]
        }
        let value: Page
    }

    private var scope: Scope?
    private var loaded = [SessionPullRequest]()
    @ObservationIgnored private(set) var reading: Task<Void, Never>?
    @ObservationIgnored private var target: NativeTarget?

    func rows(in snapshot: NativeHostSnapshot) -> [SessionPullRequest] {
        if let scope, scope == Scope(snapshot), loaded.count > snapshot.sessionPullRequests.count { return loaded }
        return snapshot.sessionPullRequests
    }

    func reconcile(_ snapshot: NativeHostSnapshot, host: NativeHostStore) {
        let next = Scope(snapshot)
        if next != scope {
            reading?.cancel()
            reading = nil
            scope = next
            loaded = next == nil ? [] : snapshot.sessionPullRequests
        }
        guard let next, let main = snapshot.main?.target, loaded.count < next.count else { return }
        if reading != nil && target == main { return }
        reading?.cancel()
        target = main
        reading = Task { [weak self, weak host] in
            guard let self, let host else { return }
            defer { if !Task.isCancelled { reading = nil } }
            var seen = Set(loaded.map(\.pull))
            let conversations = Set(snapshot.agents.map(\.id))
            var retries = 0
            while loaded.count < next.count {
                guard !Task.isCancelled, host.hasLiveSnapshot, host.snapshot?.main?.target == main,
                      host.snapshot.flatMap(Scope.init) == next else { return }
                let request = Request(target: main, revision: next.revision, offset: loaded.count)
                let reply: Reply
                do {
                    reply = try await host.request("read_session_pull_requests", request, decodeInBackground: true)
                } catch let error as NativeHostError where error.operationOnly && retries < 2 {
                    // No new cursor is guaranteed for a quiet graph. Retry only
                    // this local read, checking the exact selection each time.
                    retries += 1
                    try? await Task.sleep(for: .milliseconds(200 * retries))
                    continue
                } catch { return }
                let page = reply.value
                guard !Task.isCancelled, host.hasLiveSnapshot, host.snapshot?.main?.target == main,
                      host.snapshot.flatMap(Scope.init) == next,
                      page.home_id == next.home, page.owner_id == next.owner, page.workspace_session_id == next.session,
                      page.revision == next.revision, page.offset == loaded.count, page.count == next.count,
                      !page.rows.isEmpty, page.rows.count <= next.count - loaded.count,
                      page.rows.allSatisfy({ conversations.contains($0.conversationID) && seen.insert($0.pull).inserted })
                else { return }
                loaded += page.rows
                retries = 0
            }
        }
    }
}
