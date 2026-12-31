import Foundation
import Testing
@testable import Multplx

private let head = String(repeating: "a", count: 40)
private let base = String(repeating: "b", count: 40)
private let profile = #"{"login":"fixture","id":1}"#
private let permissions = """
{"installations":[{"id":51,"app_id":11,"app_slug":"reader","repository_selection":"selected",
 "account":{"login":"tools","id":10},"permissions":{"metadata":"read","checks":"read","statuses":"read","pull_requests":"read"}}]}
"""
private let selected = #"{"repositories":[{"full_name":"Tools/Common"}]}"#

private func reply(_ text: String = "", _ code: Int = 200, _ headers: [String: String] = [:]) -> GitHubResponse {
    GitHubResponse(code: code, payload: Data(text.utf8), headers: headers)
}

private var verified: [GitHubResponse] { [reply(profile), reply(permissions), reply(selected)] }

private func metadata(_ number: Int, state: GitHubPullState = .open, draft: Bool = false,
                      sha: String = head, target: String = base, title: String = "Example") -> GitHubResponse {
    reply("""
    {"number":\(number),"title":"\(title)","state":"\(state == .open ? "open" : "closed")",
     "merged":\(state == .merged),"draft":\(draft),"updated_at":"2024-01-01T12:00:00Z",
     "user":\(profile),"body":"Read [this](file:///never-open)","additions":3,"deletions":1,"changed_files":2,"commits":3,
     "head":{"ref":"widget","sha":"\(sha)","repo":{"full_name":"author/fork"}},
     "base":{"ref":"main","sha":"\(target)","repo":{"full_name":"Tools/Common"}}}
    """)
}

private let next = ["link": "<https://other.example/private>; rel=\"next\""]
private let file = #"[{"filename":"App.swift","status":"renamed","previous_filename":"Old.swift","additions":3,"deletions":1,"patch":"@@ -1 +1 @@\n-old\n+new","raw_url":"https://other.example/file"}]"#

private func viewer(last: GitHubResponse = metadata(1)) -> [GitHubResponse] {
    verified + [
        metadata(1),
        reply(#"{"check_runs":[{"name":"Mac","head_sha":"\#(head)","status":"completed","conclusion":"success"}]}"#),
        reply(#"{"sha":"\#(head)","statuses":[{"context":"docs","state":"pending"}]}"#),
        reply(#"[{"id":1,"state":"APPROVED","user":\#(profile),"submitted_at":"2025-01-02","body":"Reviewed","commit_id":"\#(head)"},{"state":"PENDING","body":"PRIVATE"}]"#),
        reply(#"[{"id":1,"body":"First","created_at":"2025-01-01"}]"#, 200, next),
        reply(#"[{"id":2,"body":"Follow up","created_at":"2025-01-04"}]"#),
        reply(#"[{"id":1,"body":"Here","created_at":"2025-01-03","path":"App.swift","line":42}]"#),
        reply(file, 200, next),
        reply(#"[{"filename":"Logo.png","status":"added","additions":0,"deletions":0}]"#),
        reply("[]"), last
    ]
}

/// No Keychain or process environment. A queued response can be withheld
/// until after the view, account, or owning session has gone away.
private actor LivePeer: GitHubTransport, GitHubVault {
    var requests: [URLRequest] = []
    var responses: [GitHubResponse] = []
    var hold = false
    private var continuation: CheckedContinuation<Void, Never>?

    func append(_ replies: [GitHubResponse]) { responses += replies }
    func holdNext() { hold = true }
    var waiting: Bool { continuation != nil }
    func release() { continuation?.resume(); continuation = nil }

    func send(_ request: URLRequest) async throws -> GitHubResponse {
        requests.append(request)
        guard !responses.isEmpty else { throw GitHubError.invalid }
        let response = responses.removeFirst()
        if hold {
            hold = false
            await withCheckedContinuation { continuation = $0 }
        }
        return response
    }

    func load(_ account: GitHubAccount) -> GitHubTokens { .init(access: "fixture") }
    func replace(_ pair: GitHubTokens, for account: GitHubAccount) {}
    func remove(_ account: GitHubAccount) {}
}

@MainActor private final class LiveTime {
    var now = Date()
    var delay: TimeInterval?
    private var sleeper: AsyncStream<Void>.Continuation?

    func pause(_ seconds: TimeInterval) async {
        let stream = AsyncStream<Void>.makeStream()
        sleeper = stream.continuation
        delay = seconds
        for await _ in stream.stream {}
    }

    func advance() throws {
        let amount = try #require(delay)
        now = now.addingTimeInterval(amount)
        sleeper?.finish()
        sleeper = nil
        delay = nil
    }
}

@MainActor private final class LiveSession {
    let peer = LivePeer()
    let time = LiveTime()
    let reader: CompanionGitHubReader
    let app: GitHubRegistration
    let first, second, third: GitHubPull
    let suite = "Multplx.GitHubLive." + UUID().uuidString
    let defaults: UserDefaults

    init() throws {
        let site = try GitHubSite("github.com")
        app = try GitHubRegistration(site: site, client: "Iv1.fixture")
        first = try #require(GitHubPull("Tools/Common#1", site: site))
        second = try #require(GitHubPull("tools/common#2", site: site))
        third = try #require(GitHubPull("tools/common#3", site: site))
        defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set("1", forKey: "GitHubReader.github.com/Iv1.fixture")
        let clock = GitHubLiveClock(now: { [time] in time.now }, pause: { [time] in await time.pause($0) })
        reader = CompanionGitHubReader(vault: peer, transport: peer, defaults: defaults, liveClock: clock)
    }

    func close() {
        reader.sessionChanged()
        defaults.removePersistentDomain(forName: suite)
    }

    func connect() async throws {
        await peer.append([reply(profile), reply(permissions), reply(permissions), reply(selected)])
        reader.signIn(app, resume: true)
        await reader.operation?.value
        reader.confirm(discoverAccess: true)
        await reader.operation?.value
        try #require(reader.canRead(first))
    }

    func eventually(_ condition: () async -> Bool) async throws {
        let until = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await condition()), ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(5)) }
        let passed = await condition()
        try #require(passed)
    }
}

@MainActor
struct CompanionGitHubLiveTests {
    @Test func sameHeadAndTimestampRequireCompatibleViewerTotals() throws {
        let site = try GitHubSite("review.example.invalid")
        let pull = try #require(GitHubPull("tools/common#1", site: site))
        let account = GitHubAccount(registration: .init(cli: site), id: 1)
        let cache = GitHubSessionPulls(clock: GitHubLiveClock())
        func summary(files: Int? = 2, additions: Int? = 1, deletions: Int? = 0,
                     commits: Int? = 1, seen: TimeInterval = 15) -> GitHubPullSummary {
            GitHubPullSummary(pull: pull, state: .open, title: "Totals", author: "fixture",
                              source: "widget", destination: "main", updated: "2024-01-01T12:00:00Z",
                              sha: head, draft: false, additions: additions, deletions: deletions,
                              changedFiles: files, commits: commits, observed: Date(timeIntervalSince1970: seen))
        }
        func preview(_ summary: GitHubPullSummary, _ files: [GitHubPullFile],
                     warnings: [String] = []) -> GitHubPullDetails {
            let snapshot = summary.snapshot(account: account, checks: [], statuses: [], reviews: [], warnings: warnings)
            return GitHubPullDetails(summary: summary, snapshot: snapshot, body: "", files: files, comments: [])
        }
        let source = GitHubPullFile(path: "App.swift", status: "modified", previous: nil, patch: "+line",
                                    additions: 1, deletions: 0, truncated: false)
        let binary = GitHubPullFile(path: "Logo.png", status: "added", previous: nil, patch: nil,
                                    additions: 0, deletions: 0, truncated: false)
        let initial = summary(seen: 0)
        let full = preview(initial, [source, binary])
        for (field, changed) in [("files", summary(files: 1)), ("additions", summary(additions: 2)),
                                 ("deletions", summary(deletions: 1)), ("commits", summary(commits: 2))] {
            cache.record(initial, details: full)
            cache.record(changed)
            #expect(cache.summaries[pull] == changed)
            #expect(cache.details[pull] == nil, "Changed \(field) should retire the old preview")
        }

        let clipped = GitHubPullFile(path: source.path, status: "modified", previous: nil, patch: "+li",
                                     additions: 1, deletions: 0, truncated: true)
        let partial = preview(initial, [clipped], warnings: ["Showing 1 of 2 changed files."])
        let unknown = summary(files: nil, additions: nil, deletions: nil, commits: nil, seen: 30)
        cache.record(initial, details: partial)
        cache.record(summary())
        #expect(cache.details[pull] == partial)
        cache.record(unknown)
        #expect(cache.details[pull] == partial)
        let latest = summary(files: 1, seen: 45)
        cache.record(latest)
        #expect(cache.details[pull] == nil)
        let replacement = preview(latest, [source])
        cache.record(latest, details: replacement)
        cache.record(summary(files: 1, seen: 60))
        #expect(cache.details[pull] == replacement)

        let omitted = summary(files: nil, additions: nil, deletions: nil, commits: nil, seen: 75)
        let sparse = preview(omitted, [source])
        cache.record(omitted, details: sparse)
        cache.record(summary(files: 1, seen: 90))
        #expect(cache.details[pull] == sparse)
    }

    @Test func missingViewerTotalStillRequiresRoomForEveryReturnedFile() throws {
        let site = try GitHubSite("review.example.invalid")
        let pull = try #require(GitHubPull("tools/common#1", site: site))
        let account = GitHubAccount(registration: .init(cli: site), id: 1)
        let cache = GitHubSessionPulls(clock: GitHubLiveClock())
        func summary(_ files: Int?, at time: TimeInterval) -> GitHubPullSummary {
            GitHubPullSummary(pull: pull, state: .open, title: "Preview", author: "fixture",
                              source: "topic", destination: "main", updated: "2024-01-01T12:00:00Z",
                              sha: head, draft: false, additions: nil, deletions: nil,
                              changedFiles: files, commits: nil, observed: Date(timeIntervalSince1970: time))
        }
        func preview(_ value: GitHubPullSummary, _ files: [GitHubPullFile]) -> GitHubPullDetails {
            let snapshot = value.snapshot(account: account, checks: [], statuses: [], reviews: [], warnings: [])
            return GitHubPullDetails(summary: value, snapshot: snapshot, body: "", files: files, comments: [])
        }
        let renamed = GitHubPullFile(path: "New.swift", status: "renamed", previous: "Old.swift",
                                     patch: "+clipped", additions: 50, deletions: 1, truncated: true)
        let binary = GitHubPullFile(path: "Logo.png", status: "added", previous: nil, patch: nil,
                                    additions: 0, deletions: 0, truncated: false)
        let initial = summary(nil, at: 0)
        let sparse = preview(initial, [renamed, binary])
        #expect(summary(nil, at: 15).matches(sparse))
        #expect(summary(3, at: 15).matches(sparse))
        #expect(summary(2, at: 15).matches(sparse))

        cache.record(initial, details: sparse)
        let latest = summary(1, at: 15)
        cache.record(latest)
        #expect(cache.details[pull] == nil)
        #expect(cache.summaries[pull] == latest)
        let replacement = preview(latest, [renamed])
        cache.record(latest, details: replacement)
        cache.record(summary(1, at: 30))
        #expect(cache.details[pull] == replacement)
    }

    @Test func sessionLoadsOnlyAllowedReferencesAndObservesReopening() async throws {
        let session = try LiveSession()
        defer { session.close() }
        let (reader, peer, time) = (session.reader, session.peer, session.time)
        let (a, b, c) = (session.first, session.second, session.third)
        let other = try #require(GitHubPull("https://corp.example/tools/common/pull/1"))
        let hidden = try #require(GitHubPull("https://github.com/tools/secret/pull/1"))
        await reader.observe(pulls: [a], active: true)
        #expect(await peer.requests.isEmpty)
        try await session.connect()
        #expect(!reader.canRead(other) && !reader.canRead(hidden))
        await reader.observe(pulls: [a], active: false)
        await reader.observe(pulls: [hidden, other], active: true)
        #expect(await peer.requests.count == 4)
        await peer.append(verified + [metadata(1, draft: true), metadata(2, state: .merged), metadata(3, state: .closed)])
        let key = reader.liveKey(sessionID: "one", pulls: [a], active: true)
        let widget = Task { await reader.observe(pulls: [a, b, other, a, hidden, c], active: true) }
        try await session.eventually { time.delay != nil }
        #expect(time.delay == 15)
        #expect(reader.sessionSummary(a)?.state == .open && reader.sessionSummary(a)?.draft == true)
        #expect(reader.sessionSummary(b)?.state == .merged && reader.sessionSummary(c)?.state == .closed)
        #expect(await peer.requests.count == 10)
        let value = try #require(reader.sessionSummary(c))
        #expect(GitHubSessionPulls.interval(value, changed: nil, count: 3, now: time.now) == 90)
        #expect(GitHubSessionPulls.interval(value, changed: time.now, count: 3, now: time.now) == 15)
        #expect(GitHubSessionPulls.interval(value, changed: time.now, count: 500, now: time.now) == 2000)
        await peer.append(verified + [metadata(1, state: .closed)])
        try time.advance()
        try await session.eventually { reader.sessionSummary(a)?.state == .closed && time.delay != nil }
        #expect(time.delay == 15)
        await peer.append(verified + [metadata(1, title: "Reopened")])
        try time.advance()
        try await session.eventually { reader.sessionSummary(a)?.title == "Reopened" }
        #expect(reader.sessionSummary(a)?.state == .open)
        let requests = await peer.requests
        #expect(requests.allSatisfy { $0.url?.host == "api.github.com" && $0.httpMethod == "GET" })
        #expect(!requests.contains { $0.url?.path.contains("secret") == true })
        #expect(requests.filter { $0.url?.path == "/repos/tools/common/pulls/1" }.count == 3)
        widget.cancel()
        await widget.value
        time.now = time.now.addingTimeInterval(9)
        await peer.append(verified + [metadata(1, state: .merged)])
        let resumed = Task { await reader.observe(pulls: [a], active: true) }
        try await session.eventually { reader.sessionSummary(a)?.state == .merged }
        reader.sessionChanged()
        await resumed.value
        #expect(reader.liveKey(sessionID: "one", pulls: [a], active: true) != key)
        #expect(reader.sessionSummary(a) == nil && reader.sessionSummary(b) == nil && reader.canRead(a))
    }

    @Test func focusedReadUsesTypedPagesAndRespectsHeadChanges() async throws {
        let session = try LiveSession()
        defer { session.close() }
        let (reader, peer, pull) = (session.reader, session.peer, session.first)
        try await session.connect()
        await peer.append(viewer())
        let inspector = Task { await reader.observe(pulls: [pull], active: true, focused: true) }
        try await session.eventually { reader.sessionDetails(pull) != nil }
        let item = try #require(reader.sessionDetails(pull))
        #expect(item.summary.title == "Example" && item.summary.author == "fixture")
        #expect(item.summary.commits == 3 && item.summary.additions == 3 && item.summary.deletions == 1)
        #expect(item.body == "Read [this](file:///never-open)")
        #expect(item.snapshot.checks == ["Mac · success"] && item.snapshot.statuses == ["docs · pending"])
        #expect(item.snapshot.reviews.count == 1 && item.snapshot.warnings.isEmpty)
        #expect(item.comments.map(\.body) == ["First", "Reviewed", "Here", "Follow up"])
        #expect(item.comments[1].reviewState == "APPROVED")
        #expect(item.comments[2].path == "App.swift" && item.comments[2].line == 42)
        #expect(Set(item.comments.map(\.id)).count == 4)
        #expect(item.files.map(\.path) == ["App.swift", "Logo.png"])
        #expect(item.files[0].previous == "Old.swift" && item.files[0].patch?.contains("+new") == true)
        #expect(item.files[1].patch == nil)
        let requests = await peer.requests
        #expect(requests.allSatisfy { $0.url?.host == "api.github.com" && $0.httpMethod == "GET" && $0.httpBody == nil })
        #expect(requests.filter { $0.url?.path.hasSuffix("/files") == true }.map { $0.url?.query } ==
                ["per_page=100&page=1", "per_page=100&page=2"])
        #expect(await peer.responses.isEmpty)
        await peer.append(viewer(last: metadata(1, sha: base)))
        reader.refreshSession([pull], focused: true)
        try await session.eventually { reader.sessionIssue(pull) == .moved }
        #expect(reader.sessionDetails(pull) == nil && reader.snapshot(pull) == nil)
        await peer.append(viewer(last: metadata(1, target: head)))
        reader.refreshSession([pull], focused: true)
        await reader.operation?.value
        #expect(reader.sessionIssue(pull) == .moved && reader.sessionDetails(pull) == nil)
        inspector.cancel()
        await inspector.value
    }

    @Test func lateReadsCannotPublishIntoAnotherSessionOrAfterDisconnect() async throws {
        for outcome in ["session", "disconnect", "inactive"] {
            let session = try LiveSession()
            defer { session.close() }
            let (reader, peer, pull) = (session.reader, session.peer, session.first)
            try await session.connect()
            await peer.append(verified + [metadata(1)])
            await peer.holdNext()
            let observer = Task { await reader.observe(pulls: [pull], active: true) }
            try await session.eventually { await peer.waiting }
            let inflight = try #require(reader.operation)
            #expect(reader.sessionLoading(pull))
            switch outcome {
            case "session": reader.sessionChanged()
            case "disconnect": reader.disconnect()
            default: observer.cancel()
            }
            await observer.value
            await peer.release()
            await inflight.value
            await reader.operation?.value
            #expect(!reader.sessionLoading(pull) && reader.sessionIssue(pull) == nil)
            #expect(reader.sessionSummary(pull) == nil && reader.sessionDetails(pull) == nil)
            #expect(await peer.requests.count == 5)
            #expect((reader.connection == nil) == (outcome == "disconnect"))
        }
    }
}

extension CompanionGitHubLiveTests {
    @Test func partialContentDegradesWithoutFollowingURLsOrRetainingPendingReviews() async throws {
        let session = try LiveSession()
        defer { session.close() }
        let (reader, peer, pull) = (session.reader, session.peer, session.first)
        try await session.connect()
        var responses = viewer()
        responses[4] = reply("", 404)
        responses[5] = reply("", 403)
        responses[7] = reply("bad json")
        responses.remove(at: 8)
        let large = String(repeating: "X", count: 256 * 1024)
        let longFile = #"[{"filename":"large.txt","status":"modified","additions":1,"deletions":0,"patch":"\#(large)"}]"#
        responses[9] = reply(longFile, 200, next)
        responses[10] = reply(file, 200, next)
        responses.insert(reply(file, 200, next), at: 11)
        await peer.append(responses)
        let viewer = Task { await reader.observe(pulls: [pull], active: true, focused: true) }
        try await session.eventually { reader.sessionDetails(pull) != nil }
        let details = try #require(reader.sessionDetails(pull))
        #expect(details.files.count == 2 && details.files[0].truncated)
        #expect(details.files.first?.patch?.utf8.count == 192 * 1024)
        #expect(details.comments.map(\.body) == ["Reviewed", "Here"])
        #expect(details.snapshot.warnings.contains("Checks unavailable or private"))
        #expect(details.snapshot.warnings.contains("Changed files truncated"))
        #expect(details.snapshot.warnings.contains { $0.contains("Commit statuses unavailable") })
        #expect(details.snapshot.warnings.contains { $0.contains("Conversation unavailable") })
        #expect(await peer.requests.allSatisfy { $0.url?.host == "api.github.com" })
        #expect(await peer.responses.isEmpty)
        viewer.cancel()
        await viewer.value
    }

    @Test func retryAfterBlocksAutomaticAndManualReadsWithoutErasingLastObservation() async throws {
        let session = try LiveSession()
        defer { session.close() }
        let (reader, peer, time, pull) = (session.reader, session.peer, session.time, session.first)
        try await session.connect()
        await peer.append(verified + [metadata(1), reply("", 429, ["retry-after": "120"])])
        let widget = Task { await reader.observe(pulls: [pull], active: true) }
        try await session.eventually { time.delay != nil }
        try time.advance()
        try await session.eventually { reader.live.rateLimit != nil && time.delay != nil }
        guard case .rate = reader.sessionIssue(pull) else { Issue.record("Missing rate limit"); return }
        #expect(reader.stale.contains(pull) && reader.sessionSummary(pull)?.state == .open)
        let remaining = try #require(time.delay)
        #expect(remaining > 100 && remaining < 120)
        let requests = await peer.requests.count
        reader.refreshSession([pull], focused: true)
        #expect(!reader.busy)
        #expect(await peer.requests.count == requests)
        widget.cancel()
        await widget.value
    }

    @Test func missingRowsDoNotHideValidPeersAndRevokedAccessPurgesResults() async throws {
        let session = try LiveSession()
        defer { session.close() }
        let (reader, peer, a, b) = (session.reader, session.peer, session.first, session.second)
        try await session.connect()
        await peer.append(verified + [reply("", 404), metadata(2)])
        let widget = Task { await reader.observe(pulls: [a, b], active: true) }
        try await session.eventually { reader.sessionSummary(b) != nil }
        #expect(reader.sessionIssue(a) == .missing && reader.sessionIssue(b) == nil)
        let key = reader.liveKey(sessionID: "one", pulls: [a, b], active: true)
        await peer.append([reply(permissions), reply(#"{"repositories":[]}"#)])
        reader.refreshAccess()
        await reader.operation?.value
        #expect(!reader.canRead(a) && reader.sessionSummary(b) == nil && reader.sessionIssue(a) == nil)
        #expect(reader.liveKey(sessionID: "one", pulls: [a, b], active: true) != key)
        widget.cancel()
        await widget.value
    }

    @Test func clipsBatchesAndPrioritizesTheInspectorOverADuplicateSurface() async throws {
        let session = try LiveSession()
        defer { session.close() }
        let (reader, peer, time, pull) = (session.reader, session.peer, session.time, session.first)
        try await session.connect()
        let pulls = (1...10).compactMap { GitHubPull("tools/common#\($0)", site: pull.site) }
        await peer.append(verified + (1...8).map { metadata($0) })
        let widget = Task { await reader.observe(pulls: pulls, active: true) }
        try await session.eventually { time.delay != nil }
        #expect(reader.sessionSummary(pulls[7]) != nil && reader.sessionSummary(pulls[8]) == nil)
        #expect(time.delay == 1)
        await peer.append(viewer())
        let inspector = Task { await reader.observe(pulls: [pull], active: true, focused: true) }
        try await session.eventually { reader.sessionDetails(pull) != nil && time.delay == 1 }
        await peer.append(verified + [metadata(9), metadata(10)])
        try time.advance()
        try await session.eventually { reader.sessionSummary(pulls[9]) != nil }
        #expect(await peer.responses.isEmpty)
        #expect(reader.sessionDetails(pull)?.summary.sha == head)
        let requests = await peer.requests.count
        let duplicate = Task { await reader.observe(pulls: [pull], active: true, focused: true) }
        await Task.yield()
        duplicate.cancel()
        await duplicate.value
        #expect(await peer.requests.count == requests)
        widget.cancel()
        inspector.cancel()
        await widget.value
        await inspector.value
    }

    @Test func timelineKeepsCommitsAndActionsWithoutDuplicatingDiscussion() async throws {
        let session = try LiveSession()
        defer { session.close() }
        let api = GitHubAPI(GitHubRegistration(cli: session.app.site), transport: session.peer)
        await session.peer.append([reply("""
            [{"event":"committed","sha":"1234567","author":{"name":"A","date":"2026-01-01"},"message":"First"},
             {"event":"commented"},{"event":"reviewed"},{"event":"review_requested","requested_team":{"slug":"mobile"}},
             {"event":"labeled","label":{"name":"patch"}},{"event":"commit-commented","commit_id":"0123456789"},{"event":"merged"},{"event":"future_event"}]
            """)])
        var warnings: [String] = []
        let result = try await api.activity(session.first, token: nil, warnings: &warnings)
        #expect(result.map(\.event) == ["committed","review_requested","labeled","commit-commented","merged","future_event"])
        #expect(result.map(\.detail) == ["First", "mobile", "patch", nil, nil, nil])
        #expect(result.compactMap(\.commitSHA) == ["1234567", "0123456789"])
        #expect(result.first?.created == "2026-01-01")
        #expect(warnings.isEmpty)
        #expect(await session.peer.requests.first?.url?.path == "/repos/tools/common/issues/1/timeline")
    }

    @Test func writePreflightRejectsRetargetedAndSelfReviewedPulls() async throws {
        let session = try LiveSession()
        defer { session.close() }
        let registration = GitHubRegistration(cli: session.app.site)
        let key = GitHubSnapshot.Key(account: .init(registration: registration, id: 1), pull: session.first, sha: head)
        let identity = GitHubAPI.Identity(user: GitHubUser(id: 1, login: "fixture"), app: "GitHub CLI", appID: nil)
        let api = GitHubAPI(registration, transport: session.peer)
        await session.peer.append([reply(profile), metadata(1, sha: base), reply(profile), metadata(1),
                                   reply(profile), metadata(1), reply(profile), metadata(1), reply(profile)])
        for destination in ["main", "other"] {
            await #expect(throws: GitHubError.moved) {
                try await api.validate(.update, key: key, identity: identity, destination: destination)
            }
        }
        await #expect(throws: GitHubError.denied) {
            try await api.validate(.approve(""), key: key, identity: identity, destination: "main")
        }
        try await api.validate(.update, key: key, identity: identity, destination: "main")
        #expect(await session.peer.responses.isEmpty)
    }

    @Test func cliWritesUseStdinAndNeverRetryRejectedRequests() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appending(path: "gh")
        let script = #"""
        #!/bin/sh
        echo "$*" >> "$HOME/log"
        /bin/cat > "$HOME/payload"
        printf 'HTTP/2.0 409 Conflict\r\n\r\n{}'
        exit 1
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let pull = try #require(GitHubPull("https://github.com/tools/common/pull/1"))
        let cli = GitHubCLI(site: pull.site, executable: executable, environment: ["HOME": directory.path])
        let key = GitHubSnapshot.Key(account: .init(registration: .init(cli: pull.site), id: 1), pull: pull, sha: head)
        await #expect(throws: GitHubError.moved) { try await cli.submit(.approve("Private note"), key: key) }
        let args = try String(contentsOf: directory.appending(path: "log"), encoding: .utf8)
        #expect(args == "api --hostname github.com --method POST --input - --include repos/tools/common/pulls/1/reviews\n")
        let data = try Data(contentsOf: directory.appending(path: "payload"))
        #expect(try JSONDecoder().decode([String: String].self, from: data)["body"] == "Private note")
    }

    @Test func cliIdentityIsRecheckedBeforePublishingAndSitesCannotMix() async throws {
        let session = try LiveSession()
        defer { session.close() }
        let site = session.app.site
        let registration = GitHubRegistration(cli: site)
        let account = GitHubAccount(registration: registration, id: 1)
        let identity = GitHubAPI.Identity(user: GitHubUser(id: 1, login: "fixture"), app: "GitHub CLI", appID: nil)
        let api = GitHubAPI(registration, transport: session.peer)
        let outside = try #require(GitHubPull("tools/other#3", site: site))
        let otherHost = try #require(GitHubPull("https://example.test/tools/common/pull/3"))
        for group in [[session.first, outside], [session.first, otherHost], Array(repeating: session.first, count: 9)] {
            await #expect(throws: GitHubError.configuration) {
                try await api.summaries(group, account: account, identity: identity, token: nil)
            }
        }
        #expect(await session.peer.requests.isEmpty)
        await session.peer.append([reply(profile), metadata(1), reply(#"{"id":2,"login":"other"}"#)])
        await #expect(throws: GitHubError.signIn) {
            try await api.summaries([session.first], account: account, identity: identity, token: nil)
        }
        #expect(await session.peer.requests.map { $0.url?.path } == ["/user", "/repos/tools/common/pulls/1", "/user"])
    }
}

extension CompanionGitHubLiveTests {
    @Test func cliReadsUnlistedPullWithOnlyScopedViewerGETs() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appending(path: "gh")
        let script = #"""
        #!/bin/sh
        case "$*" in
          'api --hostname github.com --method GET --include '*) ;;
          *) : > "$HOME/unexpected"; exit 1 ;;
        esac
        printf '%s\n' "$7" >> "$HOME/log"
        printf 'HTTP/2.0 200 OK\r\n\r\n'
        case "$7" in
          user) echo '{"id":1,"login":"fixture"}' ;;
          user/orgs\?*) echo '[]' ;;
          user/repos\?*) echo '[{"full_name":"tools/common"}]' ;;
          repos/tools/common/pulls/1) echo '{"number":1,"title":"CLI","state":"closed","merged":true,"draft":false,"updated_at":"2025-01-01T00:00:00Z","head":{"ref":"new","sha":"\#(head)","repo":{"full_name":"tools/common"}},"base":{"ref":"main","sha":"\#(base)","repo":{"full_name":"tools/common"}}}' ;;
          repos/tools/common/commits/\#(head)/check-runs\?*) echo '{"check_runs":[]}' ;;
          repos/tools/common/commits/\#(head)/status\?*) echo '{"sha":"\#(head)","statuses":[]}' ;;
          'repos/tools/common/pulls/1/files?per_page=100&page=1') printf '%s\n' '\#(file)' ;;
          'repos/tools/common/issues/1/timeline?per_page=100&page=1') echo '[]' ;;
          'repos/tools/common/issues/1/comments?per_page=100&page=1') echo '[{"id":1,"body":"CLI conversation","created_at":"2025-01-01"}]' ;;
          'repos/tools/common/pulls/1/comments?per_page=100&page=1'|'repos/tools/common/pulls/1/reviews?per_page=100&page=1') echo '[]' ;;
          *) : > "$HOME/unexpected"; exit 1 ;;
        esac
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let site = try GitHubSite("github.com")
        let cli = GitHubCLI(site: site, executable: executable, environment: ["HOME": directory.path])
        let peer = LivePeer()
        let reader = CompanionGitHubReader(vault: peer, transport: peer, cli: { _ in cli })
        reader.signIn(.init(cli: site))
        await reader.operation?.value
        reader.confirm(discoverAccess: true)
        await reader.operation?.value
        let pull = try #require(GitHubPull("https://github.com/Tools/Common/pull/1"))
        let other = try #require(GitHubPull("https://forge.example.test/Tools/Common/pull/1"))
        #expect(reader.canRead(pull) && !reader.canRead(other))
        let log = directory.appending(path: "log")
        let commands = try String(contentsOf: log, encoding: .utf8)
        #expect(!commands.contains("user/repos") && !commands.contains("user/orgs"))
        let inspector = Task { await reader.observe(pulls: [pull], active: true, focused: true) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !reader.busy, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        await reader.operation?.value
        let details = try #require(reader.sessionDetails(pull))
        #expect(details.summary.state == .merged && details.snapshot.warnings.isEmpty)
        #expect(details.files.first?.path == "App.swift" && details.comments.first?.body == "CLI conversation")
        reader.disconnect()
        await reader.operation?.value
        #expect(!reader.canRead(pull))
        #expect(reader.sessionDetails(pull) == nil && reader.sessionSummary(pull) == nil && reader.snapshot(pull) == nil)
        inspector.cancel()
        await inspector.value
        for endpoint in ["issues/1", "issues/1/files?per_page=100&page=1", "pulls/1/comments",
                         "pulls/1/comments?per_page=100&page=4", "pulls/1/files?per_page=100&page=1&extra=1"] {
            let url = try #require(URL(string: "https://api.github.com/repos/tools/common/" + endpoint))
            await #expect(throws: GitHubError.configuration) { try await cli.send(URLRequest(url: url)) }
        }
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "unexpected").path))
        #expect(await peer.requests.isEmpty)
    }
}

extension CompanionGitHubLiveTests {
    @Test func returningToARecentPreviewReusesTheVerifiedDetails() async throws {
        let session = try LiveSession()
        defer { session.close() }
        let (reader, peer) = (session.reader, session.peer)
        try await session.connect()
        for (index, pull) in [session.first, session.second, session.first].enumerated() {
            var content = viewer()
            content[3] = metadata(pull.number)
            content[content.count - 1] = metadata(pull.number)
            if index < 2 { await peer.append(content) }
            let inspector = Task { await reader.observe(pulls: [pull], active: true, focused: true) }
            try await session.eventually { reader.sessionDetails(pull) != nil }
            #expect(reader.live.details.count == min(index + 1, 2))
            #expect(await peer.responses.isEmpty)
            inspector.cancel()
            await inspector.value
        }
    }

    @Test func focusedMetadataChangeTriggersAnImmediateNewDiff() async throws {
        let session = try LiveSession()
        defer { session.close() }
        let (reader, peer, time, pull) = (session.reader, session.peer, session.time, session.first)
        try await session.connect()
        await peer.append(viewer())
        let inspector = Task { await reader.observe(pulls: [pull], active: true, focused: true) }
        try await session.eventually { time.delay != nil }
        #expect(time.delay == 15)
        let changed = metadata(1, state: .merged, title: "Merged result")
        var next = viewer(last: changed)
        next[3] = changed
        await peer.append(verified + [changed] + next)
        try time.advance()
        try await session.eventually { reader.sessionDetails(pull)?.summary.state == .merged }
        #expect(reader.sessionDetails(pull)?.snapshot.title == "Merged result")
        #expect(reader.snapshot(pull)?.state == "Merged")
        #expect(await peer.responses.isEmpty)
        inspector.cancel()
        await inspector.value
    }
}

extension CompanionGitHubLiveTests {
    @Test func unfocusedStateChangesKeepSettingsCurrentWithoutRefreshingOldChecks() async throws {
        let session = try LiveSession()
        defer { session.close() }
        let (reader, peer, time, pull) = (session.reader, session.peer, session.time, session.first)
        try await session.connect()
        let full = Array(viewer().prefix(7)) + [metadata(1)]
        await peer.append(full)
        reader.refresh(pull)
        await reader.operation?.value
        let old = try #require(reader.snapshot(pull))
        #expect(old.state == "Open" && old.checks == ["Mac · success"])
        await peer.append(verified + [metadata(1, state: .closed, title: "Closed unchanged head")])
        let widget = Task { await reader.observe(pulls: [pull], active: true) }
        try await session.eventually { reader.sessionSummary(pull)?.state == .closed && time.delay != nil }
        let closed = try #require(reader.snapshot(pull))
        #expect(closed.key == old.key && closed.state == "Closed" && closed.title == "Closed unchanged head")
        #expect(closed.observed == old.observed && closed.checks == old.checks)
        #expect(reader.stale.contains(pull) && reader.sessionIssue(pull) == nil)
        await peer.append(verified + [metadata(1, state: .merged)])
        try time.advance()
        try await session.eventually { reader.snapshot(pull)?.state == "Merged" && time.delay != nil }
        #expect(reader.stale.contains(pull))
        await peer.append(verified + [metadata(1, sha: base, title: "New head")])
        try time.advance()
        try await session.eventually { reader.snapshot(pull)?.key.sha == base }
        let new = try #require(reader.snapshot(pull))
        #expect(new.state == "Open" && new.checks.isEmpty && new.statuses.isEmpty && new.reviews.isEmpty)
        #expect(new.observed == old.observed && !new.warnings.isEmpty && reader.stale.contains(pull))
        await peer.append(full)
        reader.refresh(pull)
        await reader.operation?.value
        #expect(reader.sessionSummary(pull)?.sha == head && reader.snapshot(pull)?.checks == old.checks)
        #expect(!reader.stale.contains(pull))
        widget.cancel()
        await widget.value
    }

    @Test func unansweredRowsTakePriorityOverFailedBatchesAndRetriesShareTheBudget() async throws {
        let session = try LiveSession()
        defer { session.close() }
        let (reader, peer, time) = (session.reader, session.peer, session.time)
        try await session.connect()
        let pulls = (1...24).compactMap { GitHubPull("tools/common#\($0)", site: session.app.site) }
        await peer.append([reply("", 503), reply("", 503)] + verified + (17...24).map { metadata($0) })
        let widget = Task { await reader.observe(pulls: pulls, active: true) }
        try await session.eventually { reader.sessionIssue(pulls[0]) == .offline && time.delay == 1 }
        try time.advance()
        try await session.eventually { reader.sessionIssue(pulls[8]) == .offline && time.delay == 1 }
        // A slow connection has brought the first 16 rows past their retry
        // times. All eight unseen rows still need their first attempt first.
        time.now = time.now.addingTimeInterval(120)
        await peer.append([reply("", 503)])
        try time.advance()
        try await session.eventually { reader.sessionSummary(pulls[23]) != nil && time.delay == 1 }
        #expect(reader.sessionSummary(pulls[16]) != nil)
        #expect(await peer.requests.suffix(8).map { $0.url?.path } == (17...24).map { "/repos/tools/common/pulls/\($0)" })
        await peer.append([reply("", 503)])
        try time.advance()
        try await session.eventually { time.delay == 1 }
        try time.advance()
        try await session.eventually { time.delay != nil }
        #expect(time.delay == 94)
        #expect(await peer.responses.isEmpty)
        widget.cancel()
        await widget.value
    }
}
