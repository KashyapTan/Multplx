import Foundation
import HostBridge
import Testing
@testable import Multplx

enum PullPageFault: CaseIterable, Sendable {
    case none, wrongSession, overloadedOnce, alwaysTimeout
}

private actor PullPagePeer: NativeHostTransport {
    private struct Request: Decodable {
        let op: String
        let target: NativeTarget?
        let offset: Int?
        let revision: String?
    }

    private struct Envelope: Encodable {
        let v = 1
        let id, type: String
        var snapshot: NativeHostSnapshot?
        var value: Page?
    }

    private struct Page: Encodable {
        let home_id, owner_id, workspace_session_id, revision: String
        let offset, count: Int
        let rows: [SessionPullRequest]
    }

    var snapshot: NativeHostSnapshot
    let rows: [SessionPullRequest]
    let fault: PullPageFault
    private(set) var reads = [Int]()

    init(_ snapshot: NativeHostSnapshot, rows: [SessionPullRequest], fault: PullPageFault) {
        self.snapshot = snapshot
        self.rows = rows
        self.fault = fault
    }

    func project(_ next: NativeHostSnapshot) { snapshot = next }

    func exchange(_ data: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let request = try JSONDecoder().decode(Request.self, from: data)
        if request.op == "hello" || request.op == "snapshot" {
            return try JSONEncoder().encode(Envelope(id: id, type: "snapshot", snapshot: snapshot))
        }
        guard request.op == "read_session_pull_requests", request.target == snapshot.main?.target,
              let offset = request.offset, rows.indices.contains(offset),
              let revision = request.revision, revision == snapshot.sessionPullRequestRevision,
              let session = snapshot.workspaceSessionID else { throw NativeHostError.invalidFrame }
        reads.append(offset)
        if offset == 2 {
            if fault == .overloadedOnce && reads.count == 2 { throw NativeHostError.overloaded }
            if fault == .alwaysTimeout { throw NativeHostError.timedOut }
        }
        let page = Page(home_id: snapshot.homeID, owner_id: snapshot.ownerID,
                        workspace_session_id: fault == .wrongSession ? "other" : session, revision: revision,
                        offset: offset, count: rows.count, rows: [rows[offset]])
        return try JSONEncoder().encode(Envelope(id: id, type: "settings", value: page))
    }
}

@Suite @MainActor struct SessionPullRequestsTests {
    @Test func wireReferencesAreCanonicalAndTiedToGraphMembers() throws {
        let pull = try #require(GitHubPull("https://github.com/team/repo/pull/21"))
        let row = SessionPullRequest(pull: pull, conversationID: "main", messageID: "answer")
        let data = try JSONEncoder().encode(row)
        #expect(try JSONDecoder().decode(SessionPullRequest.self, from: data) == row)
        for url in [
            "https://user:secret@github.com/team/repo/pull/21",
            "https://github.com/team/repo/pull/21?token=PRIVATE",
            "https://github.com/team/repo/pull/21/files",
            "file:///private",
            "https://github.com/team/repo/pull/0"
        ] {
            let json = try JSONEncoder().encode(["url": url, "conversation_id": "main"])
            #expect(throws: NativeHostError.self) { try JSONDecoder().decode(SessionPullRequest.self, from: json) }
        }
        var snapshot = ChatFixture.projection([ChatFixture.agent()])
        try snapshot.validate()
        #expect(snapshot.sessionPullRequests.isEmpty && !snapshot.sessionPullRequestsTruncated)
        snapshot.sessionPullRequests = [row, row]
        #expect(throws: NativeHostError.self) { try snapshot.validate() }
        snapshot.sessionPullRequests = [SessionPullRequest(pull: pull, conversationID: "elsewhere")]
        #expect(throws: NativeHostError.self) { try snapshot.validate() }
        #expect(HostOperation("read_session_pull_requests", ordinary: 10).readOnly)
    }

    @Test(arguments: PullPageFault.allCases)
    func readsOverflowOnlyForTheMatchingLiveGraph(fault: PullPageFault) async throws {
        let main = ChatFixture.agent()
        var archived = ChatFixture.agent("archived")
        archived.archived = true
        var projection = ChatFixture.projection([main, archived])
        projection.workspaceSessionID = main.id
        projection.workspaceSessions = [NativeWorkspaceSession(id: main.id, title: "First", updatedAtMs: 1,
                                                               activeCount: 0, pendingCount: 0)]
        let rows = try (1...3).map { number in
            let pull = try #require(GitHubPull("https://github.com/team/repo/pull/\(number)"))
            return SessionPullRequest(pull: pull, conversationID: number == 1 ? main.id : archived.id)
        }
        projection.sessionPullRequests = [rows[0]]
        projection.sessionPullRequestRevision = "page"
        projection.sessionPullRequestCount = rows.count
        let peer = PullPagePeer(projection, rows: rows, fault: fault)
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let host = NativeHostStore(home: home, transport: peer)
        await host.refresh()
        await host.pullRequestPages.reading?.value
        #expect(host.hasLiveSnapshot)
        let expected: ([Int], Int) = switch fault {
        case .none: ([1, 2], 3)
        case .wrongSession: ([1], 1)
        case .overloadedOnce: ([1, 2, 2], 3)
        case .alwaysTimeout: ([1, 2, 2, 2], 2)
        }
        #expect(host.sessionPullRequests == Array(rows.prefix(expected.1)))
        #expect(host.sessionPullRequestsTruncated == (expected.1 < rows.count))
        #expect(await peer.reads == expected.0)

        var next = ChatFixture.projection([main], cursor: projection.cursor + 1)
        next.workspaceSessionID = main.id
        next.workspaceSessions = projection.workspaceSessions
        await peer.project(next)
        await host.refresh()
        #expect(host.sessionPullRequests.isEmpty && !host.sessionPullRequestsTruncated)
        #expect(host.pullRequestPages.reading == nil)
    }
}
