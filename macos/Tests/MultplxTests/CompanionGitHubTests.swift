import Foundation
import Testing
import UserNotifications
@testable import Multplx

private let hashA = String(repeating: "a", count: 40)
private let hashB = String(repeating: "b", count: 40)
private let user = #"{"id":74,"login":"octo"}"#
private let permissions = """
{"total_count":1,"installations":[{"id":87,"app_id":11,"app_slug":"reader","repository_selection":"selected",
 "account":{"login":"Team","id":111},"permissions":{"metadata":"read","checks":"read","statuses":"read","pull_requests":"read"}}]}
"""

private func response(_ body: String = "", _ code: Int = 200, _ headers: [String: String] = [:]) -> GitHubResponse {
    GitHubResponse(code: code, payload: Data(body.utf8), headers: headers)
}

private func metadata(_ sha: String = hashA) -> GitHubResponse {
    response("""
    {"number":23,"title":"Private test","draft":false,"state":"open","merged":false,"updated_at":"2026-10-01T01:02:03Z",
     "base":{"ref":"main","sha":"\(hashB)","repo":{"full_name":"team/project"}},
     "head":{"ref":"feature","sha":"\(sha)","repo":{"full_name":"contributor/project"}}}
    """, 200, ["etag":"\"pull-\(sha)\""])
}

private let selectedProject = response(#"{"repositories":[{"full_name":"Team/Project"}]}"#)

private func reading(last: GitHubResponse = metadata(), run: String = "skipped") -> [GitHubResponse] {
    [response(user), response(permissions), selectedProject, metadata(),
     response("""
        {"check_runs":[{"head_sha":"\(hashA)","status":"completed","name":"test","conclusion":"\(run)"}]}
        """),
     response("""
        {"sha":"\(hashA)","statuses":[{"context":"ci","state":"pending"},{"context":"docs","state":"failure"}]}
        """),
     response("""
        [{"user":\(user),"state":"DISMISSED","commit_id":"\(hashB)"},
         {"user":\(user),"state":"APPROVED","commit_id":"\(hashA)"}]
        """), last]
}

private actor Peer: GitHubTransport {
    var requests: [URLRequest] = []
    var delays: [Int] = []
    var responses: [GitHubResponse]
    private var suspended: CheckedContinuation<Void,Never>?
    private var gate: AsyncStream<Void>.Continuation?
    init(_ responses: [GitHubResponse]) { self.responses = responses }
    func append(_ next: [GitHubResponse]) { responses.append(contentsOf: next) }
    func pause(_ delay: Int) { delays.append(delay) }
    func suspendNext(_ gate: AsyncStream<Void>.Continuation) { self.gate = gate }
    func release() { suspended?.resume(); suspended = nil }
    func send(_ request: URLRequest) async throws -> GitHubResponse {
        requests.append(request)
        if let gate {
            self.gate = nil
            await withCheckedContinuation { suspended = $0; gate.yield(); gate.finish() }
        }
        guard !responses.isEmpty else { throw GitHubError.invalid }
        return responses.removeFirst()
    }
}

private actor Vault: GitHubVault {
    var entries: [GitHubAccount: GitHubTokens] = [:]
    func load(_ account: GitHubAccount) throws -> GitHubTokens {
        guard let pair = entries[account] else { throw GitHubError.signIn }
        return pair
    }
    func replace(_ pair: GitHubTokens, for account: GitHubAccount) { entries[account] = pair }
    func remove(_ account: GitHubAccount) { entries[account] = nil }
}

private func registration(_ host: String = "github.com") throws -> GitHubRegistration {
    try GitHubRegistration(site: GitHubSite(host), client: "Iv1.fixture")
}

private func grant(_ host: String = "github.com") -> GitHubResponse {
    response("""
      {"user_code":"ABCD-1234","device_code":"challenge","verification_uri":"https://\(host)/login/device",
       "expires_in":900,"interval":1}
      """)
}

private let token = response(#"{"token_type":"bearer","access_token":"ghu_fixture","expires_in":3600,"refresh_token":"ghr_fixture","refresh_token_expires_in":7200}"#)

private func sample(_ registration: GitHubRegistration) throws -> (GitHubPull, GitHubAccount, GitHubAPI.Identity) {
    let pull = try #require(GitHubPull("Team/Project#23", site: registration.site))
    let account = GitHubAccount(registration: registration, id: 74)
    let identity = GitHubAPI.Identity(user: .init(id: 74, login: "octo"), app: "reader", appID: 11)
    return (pull, account, identity)
}

struct CompanionGitHubTests {
    @Test func referencesAndOrigins() throws {
        let cloud = try registration()
        let regional = try registration("team.ghe.com")
        let server = try registration("https://code.corp.test")
        #expect(cloud.site.api.absoluteString == "https://api.github.com")
        #expect(regional.site.api.absoluteString == "https://api.team.ghe.com")
        #expect(server.site.api.absoluteString == "https://code.corp.test/api/v3")
        let refs = GitHubPull.links(in: "#23 team/project#23 [link](https://team.ghe.com/Team/Project/pull/23/files) https://code.corp.test/team/project/pull/23", site: cloud.site)
        #expect(Set(refs).count == 3)
        #expect(refs.first?.url.absoluteString == "https://github.com/team/project/pull/23")
        #expect(GitHubPull("#23", site: cloud.site) == nil)
        #expect(GitHubPull.ambiguous(in: "Review PR #23"))
        #expect(!GitHubPull.ambiguous(in: "repo/project#23"))
        #expect(GitHubPull("team/..#23", site: cloud.site) == nil)
        #expect(GitHubPull("https://x@github.com/team/project/pull/23") == nil)
        #expect(GitHubPull("https://github.com/team/%2e%2e/pull/23") == nil)
        for bad in ["http://github.com","https://gh.test@github.com","https://github.com:8080",
                    "api.github.com","api.team.ghe.com","github.com?query","abc#def","a..com"] {
            #expect(throws: GitHubError.configuration) { try GitHubSite(bad) }
        }
        #expect(throws: GitHubError.configuration) { try GitHubSite("tenant.ghe.com", kind: .server) }
    }

    @Test func userInitiatedDeviceAuthorizationAndRotation() async throws {
        let app = try registration("lab.ghe.com")
        let peer = Peer([grant(app.site.host), response(#"{"error":"authorization_pending"}"#),
                         response(#"{"error":"slow_down"}"#), token,
                         response(#"{"access_token":"ghu_next","refresh_token":"ghr_next","expires_in":1800,"refresh_token_expires_in":7200,"token_type":"bearer"}"#)])
        let api = GitHubAPI(app, transport: peer, pause: { await peer.pause($0) })
        let pair = try await api.device { code, url in
            #expect(code == "ABCD-1234")
            #expect(url.absoluteString == "https://lab.ghe.com/login/device")
        }
        #expect(await peer.delays == [1, 1, 6])
        let renewed = try await api.renew(pair)
        #expect(renewed.access == "ghu_next" && renewed.refresh == "ghr_next")
        let requests = await peer.requests
        #expect(requests.count == 5)
        for request in requests {
            #expect(request.url?.host == app.site.host)
            #expect(request.httpMethod == "POST" && request.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(["/login/device/code","/login/oauth/access_token"].contains(request.url?.path ?? ""))
            let body = try JSONDecoder().decode([String:String].self, from: request.httpBody ?? Data())
            #expect(body["client_id"] == app.client)
            #expect(body["client_secret"] == nil && body["scope"] == nil)
        }
    }

    @Test func deniedMisdirectedAndExpiredDevice() async throws {
        let peer = Peer([grant("other.test"), grant(), response(#"{"error":"access_denied"}"#),
                         grant(), response(#"{"error":"expired_token"}"#), grant(), response(#"{"error":"device_flow_disabled"}"#)])
        let api = GitHubAPI(try registration(), transport: peer, pause: { _ in })
        for reason in [GitHubError.device, .denied, .expired, .device] {
            await #expect(throws: reason) { try await api.device { _,_ in } }
        }
    }

    @Test func readOnlyRequestsAreBoundToBaseAndCurrentHead() async throws {
        let app = try registration()
        let (pr, account, identity) = try sample(app)
        let peer = Peer(reading(last: response("",304)))
        let api = GitHubAPI(app, transport: peer)
        let result = try await api.read(pr, account: account, identity: identity, token: "fixture")
        #expect(result.key.pull == pr && result.key.sha == hashA && result.key.account == account)
        #expect(result.checks == ["test · skipped"])
        #expect(result.statuses == ["ci · pending", "docs · failure"])
        #expect(result.reviews.first?.state == "DISMISSED")
        #expect(result.reviews.first?.commit != result.key.sha)
        let requests = await peer.requests
        let base = "/repos/team/project"
        #expect(requests.compactMap { $0.url?.path } == ["/user","/user/installations","/user/installations/87/repositories","\(base)/pulls/23",
            "\(base)/commits/\(hashA)/check-runs","\(base)/commits/\(hashA)/status","\(base)/pulls/23/reviews","\(base)/pulls/23"])
        for request in requests {
            #expect(request.httpMethod == "GET" && request.httpBody == nil)
            #expect(request.url?.host == "api.github.com")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        }
        #expect(requests.last?.value(forHTTPHeaderField: "If-None-Match") != nil)
    }

    @Test func rejectHostAccountHeadAndInstallationChanges() async throws {
        let app = try registration()
        let (pr, account, identity) = try sample(app)
        let (other, otherAccount, _) = try sample(registration("tenant.ghe.com"))
        let peer = Peer(reading(last:metadata(hashB)))
        let api = GitHubAPI(app, transport: peer)
        await #expect(throws: GitHubError.configuration) {
            try await api.read(other, account: account, identity: identity, token: "fixture")
        }
        await #expect(throws: GitHubError.configuration) {
            try await api.read(pr, account: otherAccount, identity: identity, token: "fixture")
        }
        #expect(await peer.requests.isEmpty)
        await #expect(throws: GitHubError.moved) {
            try await api.read(pr, account: account, identity: identity, token: "fixture")
        }
        await peer.append([response(user), response(user), response(permissions.replacingOccurrences(of: "read", with: "write")),
                           response(user), response(#"{"installations":[]}"#)])
        await #expect(throws: GitHubError.signIn) {
            try await api.verify("fixture", expected: .init(registration: app, id: 75))
        }
        await #expect(throws: GitHubError.privileges) { try await api.verify("fixture") }
        await #expect(throws: GitHubError.installation) { try await api.verify("fixture") }
    }

    @Test func serverVersionsSSOAndRateLimits() async throws {
        let peer = Peer([response(user),
                         response(user, 200, ["x-github-enterprise-version":"3.24.1"]),
                         response(permissions, 200, ["x-github-enterprise-version":"3.24.1"]),
                         response("", 403, ["x-github-sso":"required"]), response("",401), response("",404),
                         response("",302,["location":"https://other.test"]), response("",429,["retry-after":"120"])])
        let now = Date()
        let api = GitHubAPI(try registration("corp.test"), transport: peer, now: { now })
        await #expect(throws: GitHubError.server) { try await api.verify("fixture") }
        let identity = try await api.verify("fixture")
        #expect(identity.user.id == 74)
        let rate = GitHubError.rate(now.addingTimeInterval(120))
        for error in [GitHubError.sso, .signIn, .missing, .invalid, rate, rate] {
            await #expect(throws: error) { try await api.verify("fixture") }
        }
        let requests = await peer.requests
        #expect(requests.count == 8)
        #expect(requests.allSatisfy { $0.url?.absoluteString.hasPrefix("https://corp.test/api/v3/user") == true })
    }

    @Test func paginationAndPrivateForkArePartial() async throws {
        var script = reading()
        script[5] = response("",404)
        var checks = script[4]
        checks.headers["link"] = "<https://attacker.test/>; rel=\"next\""
        script.replaceSubrange(4...4, with: [checks,checks,checks])
        let peer = Peer(script)
        let app = try registration()
        let (pr, account, identity) = try sample(app)
        let result = try await GitHubAPI(app, transport: peer).read(pr, account: account, identity: identity, token: "fixture")
        #expect(result.warnings == ["Checks truncated", "Commit statuses unavailable or private"])
        #expect(await peer.requests.allSatisfy { $0.url?.host == "api.github.com" })
    }

    @Test @MainActor func readerSessionDisconnectAndLateResponses() async throws {
        let suite = "Multplx.Reader.Test." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = try registration()
        let (pull, account, _) = try sample(app)
        let peer = Peer([grant(), token, response(user), response(permissions)])
        let vault = Vault()
        let reader = CompanionGitHubReader(vault: vault, transport: peer, defaults: defaults)
        #expect(await peer.requests.isEmpty)
        reader.signIn(app)
        await reader.operation?.value
        #expect(reader.candidate?.account == account)
        #expect(await vault.entries.isEmpty)
        reader.confirm()
        await reader.operation?.value
        #expect(reader.connection?.account == account)
        #expect(reader.saved(app) == account)
        let regional = try registration("tenant.ghe.com")
        #expect(reader.saved(regional) == nil)
        let (otherPull, _, _) = try sample(regional)
        reader.refresh(otherPull)
        #expect(!reader.busy)
        await vault.replace(.init(access: "ghu_expiring", expires: Date(), refresh: "ghr_old",
                                  refreshExpires: Date().addingTimeInterval(3600)), for: account)
        await peer.append([token] + reading())
        reader.refresh(pull)
        reader.refresh(pull)
        await reader.operation?.value
        #expect(try await vault.load(account).refresh == "ghr_fixture")
        #expect(await peer.requests.count == 13)
        #expect(reader.snapshot(pull)?.key.sha == hashA)
        #expect(reader.snapshot(otherPull) == nil)

        let target = NativeTarget(homeID: "root", ownerID: "owner", epoch: 1, conversationID: "c",
                                  taskID: "work", attemptID: "a", generation: 2, revision: 3,
                                  executionID: "e", sessionID: nil, turnID: nil)
        var delivered: [String] = []
        var removed: [String] = []
        let notices = Notices(defaults: defaults, delivery: .init(available: true, authorize: { true }, add: {
            delivered.append($0.identifier)
            #expect($0.content.userInfo["task"] as? String == $0.identifier)
            #expect(!$0.content.body.contains("Private test"))
        }, remove: { removed += $0 }))
        await notices.setEnabled(true)
        reader.watch(pull, target: target, notices: notices)
        #expect(reader.watching(pull))
        await peer.append(reading(run: "success") + reading(run: "success") + [response("",503)])
        for _ in 0..<3 {
            reader.refresh(pull)
            await reader.operation?.value
        }
        #expect(delivered.count == 1)
        #expect(delivered.first?.hasPrefix("github:") == true)
        #expect(reader.stale.contains(pull))
        #expect(reader.snapshot(pull)?.checks == ["test · success"])
        await peer.append(reading(last: metadata(hashB)))
        reader.refresh(pull)
        await reader.operation?.value
        #expect(reader.issue == .moved)
        #expect(reader.snapshot(pull) == nil)
        #expect(removed == delivered)
        await peer.append(reading() + [response("",403, ["x-github-sso": "required"])])
        reader.refresh(pull)
        await reader.operation?.value
        #expect(reader.snapshot(pull) != nil && !reader.stale.contains(pull))
        reader.refresh(pull)
        await reader.operation?.value
        #expect(reader.issue == .sso)
        #expect(reader.snapshot(pull) == nil && !reader.watching(pull))

        let gate = AsyncStream<Void>.makeStream()
        await peer.append(reading())
        await peer.suspendNext(gate.continuation)
        reader.refresh(pull)
        let inflight = reader.operation
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            gate.continuation.finish()
        }
        for await _ in gate.stream { break }
        timeout.cancel()
        reader.disconnect()
        await reader.operation?.value
        await peer.release()
        await inflight?.value
        #expect(reader.connection == nil && reader.snapshot(pull) == nil && reader.saved(app) == nil)
        #expect(await vault.entries.isEmpty)
    }

    @Test @MainActor func cancelDeviceAuthorizationBeforeResponse() async throws {
        let suite = "Multplx.Reader.Test." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gate = AsyncStream<Void>.makeStream()
        let peer = Peer([grant()])
        let vault = Vault()
        let reader = CompanionGitHubReader(vault: vault, transport: peer, defaults: defaults)
        await peer.suspendNext(gate.continuation)
        reader.signIn(try registration())
        let inflight = reader.operation
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            gate.continuation.finish()
        }
        for await _ in gate.stream { break }
        timeout.cancel()
        reader.cancel()
        await peer.release()
        await inflight?.value
        #expect(reader.device == nil && reader.candidate == nil && !reader.busy)
        #expect(await vault.entries.isEmpty)
        #expect(await peer.requests.count == 1)
    }

    @Test @MainActor func savedAccountsDoNotShareDetailsAfterRevocation() async throws {
        let suite = "Multplx.Reader.Test." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let vault = Vault()
        let peer = Peer([])
        let reader = CompanionGitHubReader(vault: vault, transport: peer, defaults: defaults)
        var keys = Set<GitHubSnapshot.Key>()
        for (host, id) in [("github.com",74), ("github.com",75), ("team.ghe.com",74)] {
            let registration = try registration(host)
            let account = GitHubAccount(registration: registration, id: UInt64(id))
            let (pr, _, _) = try sample(registration)
            let profile = response(user.replacingOccurrences(of: "74", with: String(id)))
            let access = "ghu_fixture_\(id)"
            defaults.set(String(id), forKey: "GitHubReader.\(host)/\(registration.client)")
            await vault.replace(.init(access: access), for: account)
            var rows = reading()
            rows[0] = profile
            await peer.append([profile, response(permissions)] + rows + [response("",401)])
            reader.signIn(registration, resume: true)
            await reader.operation?.value
            #expect(reader.candidate?.account == account)
            reader.confirm()
            await reader.operation?.value
            #expect(reader.snapshot(pr) == nil)
            reader.refresh(pr)
            await reader.operation?.value
            let snapshot = try #require(reader.snapshot(pr))
            #expect(snapshot.key.account == account)
            keys.insert(snapshot.key)
            reader.refresh(pr)
            await reader.operation?.value
            #expect(reader.connection == nil && reader.snapshot(pr) == nil && reader.saved(registration) == nil)
            #expect(reader.issue == .signIn)
            #expect(await vault.entries.isEmpty)
        }
        #expect(keys.count == 3)
    }

    @Test func invalidRefreshNeverRequestsMoreAccess() async throws {
        let peer = Peer([response(#"{"error":"bad_refresh_token"}"#)])
        let api = GitHubAPI(try registration(), transport: peer)
        let pair = GitHubTokens(access: "ghu_fixture", refresh:"ghr_test", refreshExpires: Date().addingTimeInterval(60))
        await #expect(throws: GitHubError.signIn) { try await api.renew(pair) }
        let requests = await peer.requests
        #expect(requests.count == 1 && requests.first?.url?.path == "/login/oauth/access_token")
    }
}

extension CompanionGitHubTests {
    @Test func conversationMentionMustBelongToSelectedRepositoriesBeforeReadingMetadata() async throws {
        let app = try registration()
        let (_, account, identity) = try sample(app)
        let links = GitHubPull.links(in: "See Team/Other#1 and Team/Project#23", site: app.site)
        let other = try #require(links.first)
        let allowed = try #require(links.last)
        let peer = Peer([response(user), response(permissions), selectedProject])
        let api = GitHubAPI(app, transport: peer)
        await #expect(throws: GitHubError.installation) {
            try await api.read(other, account: account, identity: identity, token: "fixture")
        }
        #expect(await peer.requests.map { $0.url?.path } ==
            ["/user", "/user/installations", "/user/installations/87/repositories"])
        var script = reading()
        script.insert(response(#"{"repositories":[]}"#, 200, ["link": "<https://other.test/>; rel=\"next\""]), at: 2)
        await peer.append(script)
        let details = try await api.read(allowed, account: account, identity: identity, token: "fixture")
        #expect(details.key.pull == allowed && details.key.account == account)
        #expect(await peer.requests.allSatisfy { $0.url?.host == "api.github.com" })
    }

    @Test func discoveryRequiresSelectedInstallationAndValidatesBaseAndSite() async throws {
        let app = try registration()
        let (_, account, identity) = try sample(app)
        let repository = try #require(GitHubRepository("github.com/team/project"))
        for invalid in ["github.com/team/../project", "token@github.com/team/project", "github.com/team/project?secret"] {
            #expect(GitHubRepository(invalid) == nil)
        }
        let other = try #require(GitHubRepository("other.ghe.com/team/project"))
        let selected = response(permissions)
        let access = selectedProject
        let valid = #"[{"base":{"repo":{"full_name":"Team/Project"}},"title":"Topic","number":4,"state":"open"}]"#
        let peer = Peer([response(user), selected, access, response(valid, 200, ["link":"<https://other.test/>; rel=\"next\""])])
        let api = GitHubAPI(app, transport: peer)
        await #expect(throws: GitHubError.configuration) {
            try await api.openPulls(other, account: account, identity: identity, token: "fixture")
        }
        #expect(await peer.requests.isEmpty)
        let result = try await api.openPulls(repository, account: account, identity: identity, token: "fixture")
        #expect(result.more && result.items.first?.id.number == 4 && result.account == account)
        let requests = await peer.requests
        #expect(requests.map { $0.url?.path } == ["/user", "/user/installations", "/user/installations/87/repositories", "/repos/team/project/pulls"])
        #expect(requests.allSatisfy { $0.url?.host == "api.github.com" && $0.httpMethod == "GET" })
        await peer.append([response(user), selected, response(#"{"repositories":[]}"#)])
        await #expect(throws: GitHubError.installation) {
            try await api.openPulls(repository, account: account, identity: identity, token: "fixture")
        }
        await peer.append([response(user), selected, access, response(valid.replacingOccurrences(of: "Team", with: "Other"))])
        await #expect(throws: GitHubError.invalid) {
            try await api.openPulls(repository, account: account, identity: identity, token: "fixture")
        }
    }
}

extension CompanionGitHubTests {
    @Test func standardRegistrationAndSelectedInstallationDiscovery() async throws {
        let app = try registration()
        #expect(GitHubRegistration.standard(app.site, bundledClient: app.client) == app)
        #expect(GitHubRegistration.standard(app.site, bundledClient: nil).usesCLI)
        for host in ["tenant.ghe.com", "git.example.com"] {
            let site = try GitHubSite(host)
            #expect(GitHubRegistration.standard(site, bundledClient: app.client).usesCLI)
        }
        let (_, account, identity) = try sample(app)
        let peer = Peer([response(permissions), response(#"{"repositories":[{"full_name":"Team/Project"},{"full_name":"unrelated/project"}]}"#)])
        let result = try await GitHubAPI(app, transport: peer).access(account, identity: identity, token: "fixture")
        #expect(result.organizations == ["Team"])
        #expect(result.repositories.map(\.name) == ["team/project"])
    }

    @Test func cliUsesOnlyItsOwnProfileAndTransportSettings() {
        let profile = GitHubCLIProfile(home: URL(filePath: "/fixture"), source: [
            "HOME": "/unexpected", "GITHUB_TOKEN": "private", "GH_TOKEN": "secret", "GH_HOST": "another.test",
            "GH_CONFIG_DIR": "/fixture/gh", "GH_DEBUG": "api", "GH_BROWSER": "unsafe",
            "HTTPS_PROXY": "https://proxy.test", "SSL_CERT_FILE": "/fixture/certs"
        ])
        #expect(profile.environment["HOME"] == "/fixture")
        #expect(profile.environment["GH_CONFIG_DIR"] == "/fixture/gh")
        #expect(profile.environment["HTTPS_PROXY"] == "https://proxy.test")
        #expect(profile.environment["SSL_CERT_FILE"] == "/fixture/certs")
        for key in ["GITHUB_TOKEN", "GH_TOKEN", "GH_HOST", "GH_DEBUG", "GH_BROWSER"] {
            #expect(profile.environment[key] == nil)
        }
    }

    @Test func cliRejectsWrongOriginCredentialsAndUnexpectedDevice() async throws {
        let site = try GitHubSite("git.company.test")
        let cli = GitHubCLI(site: site, executable: URL(filePath: "/missing"), environment: [:])
        var request = URLRequest(url: site.api.appending(path: "user"))
        request.setValue("Bearer fixture", forHTTPHeaderField: "Authorization")
        await #expect(throws: GitHubError.configuration) { try await cli.send(request) }
        for path in ["user/emails", "repos/team/project/contents", "repos/team/project/pulls/7/comments"] {
            request = URLRequest(url: site.api.appending(path: path))
            await #expect(throws: GitHubError.configuration) { try await cli.send(request) }
        }
        request = URLRequest(url: try GitHubSite("github.com").api.appending(path: "user"))
        await #expect(throws: GitHubError.configuration) { try await cli.send(request) }
        let code = Data("! First copy your one-time code: ABCD-EF12\nOpen this URL to continue in your web browser: https://other.test/login/device\n".utf8)
        #expect(GitHubCLI.code(code, for: site.origin.appending(path: "login/device")) == nil)
        let denied = Data("HTTP/2.0 403 Forbidden\nX-GitHub-SSO: required\r\nSet-Cookie: private\r\n\r\n{}".utf8)
        let result = try GitHubCLI.response(denied, status: 1)
        #expect(result.code == 403 && result.headers == ["x-github-sso": "required"])
    }

    @Test @MainActor func cliLoginReuseSelectionRevocationAndDisconnect() async throws {
        let suite = "GitHubCLI." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appending(path: suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let executable = folder.appending(path: "gh")
        let script = #"""
        #!/bin/sh
        echo "$*" >> "$HOME/commands"
        case "$*" in
          'auth login --hostname github.com --web --skip-ssh-key')
            echo '! First copy your one-time code: ABCD-EF12' >&2
            echo 'Open this URL to continue in your web browser: https://github.com/login/device' >&2
            echo 74 > "$HOME/account"
            exit 0 ;;
          'api --hostname github.com --method GET --include '*) ;;
          *) exit 5 ;;
        esac
        [ -f "$HOME/account" ] || exit 4
        read -r id < "$HOME/account"
        printf 'HTTP/2.0 200 OK\nContent-Type: application/json\r\n\r\n'
        case "$7" in
          user) echo "{\"id\":$id,\"login\":\"octo\"}" ;;
          user/orgs\?*) echo '[{"id":2,"login":"team"}]' ;;
          user/repos\?*) echo '[{"full_name":"team/project"}]' ;;
          repos/team/project/pulls\?*) echo '[{"base":{"repo":{"full_name":"Team/Project"}},"title":"Topic","number":4,"state":"open"}]' ;;
          *) exit 5 ;;
        esac
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let site = try GitHubSite("github.com")
        let cli = GitHubCLI(site: site, executable: executable, environment: ["HOME": folder.path])
        let app = GitHubRegistration(cli: site)
        let vault = Vault()
        let reader = CompanionGitHubReader(vault: vault, transport: Peer([]), defaults: defaults, cli: { _ in cli })
        let commands = folder.appending(path: "commands")
        let account = folder.appending(path: "account")
        reader.signIn(app)
        await reader.operation?.value
        #expect(reader.issue == .cliLogin && reader.candidate == nil)
        #expect(try String(contentsOf: commands, encoding: .utf8) == "api --hostname github.com --method GET --include user\n")
        let (events, stream) = AsyncStream<String>.makeStream()
        try await cli.login { code, url in stream.yield(code + " " + url.absoluteString) }
        stream.finish()
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == "ABCD-EF12 https://github.com/login/device")
        reader.signIn(app)
        await reader.operation?.value
        try #require(reader.candidate?.account.id == 74)
        #expect(reader.access == nil)
        reader.confirm(discoverAccess: true)
        await reader.operation?.value
        #expect(reader.access?.organizations == ["team"])
        let repo = try #require(reader.access?.repositories.first)
        reader.discover(repo)
        await reader.operation?.value
        #expect(reader.issue == .selection)
        #expect(try !String(contentsOf: commands, encoding: .utf8).contains("repos/team/project"))
        reader.allow(repo, enabled: true)
        reader.discover(repo)
        await reader.operation?.value
        #expect(reader.discovery?.items.first?.title == "Topic")
        reader.allow(repo, enabled: false)
        #expect(reader.discovery == nil && reader.allowed.isEmpty)
        try "75\n".write(to: account, atomically: true, encoding: .utf8)
        reader.refreshAccess()
        await reader.operation?.value
        #expect(reader.issue == .signIn && reader.connection == nil && reader.access == nil)
        reader.signIn(app)
        await reader.operation?.value
        reader.confirm()
        await reader.operation?.value
        #expect(reader.connection?.account.id == 75)
        reader.disconnect()
        await reader.operation?.value
        #expect(reader.connection == nil && reader.removal == nil)
        #expect(await vault.entries.isEmpty)
        #expect(try String(contentsOf: account, encoding: .utf8) == "75\n")
        let history = try String(contentsOf: commands, encoding: .utf8)
        #expect(history.components(separatedBy: "auth login").count == 2)
        #expect(!history.contains("token") && !history.contains("logout"))
        try FileManager.default.removeItem(at: account)
        reader.signIn(app, login: true)
        await reader.operation?.value
        reader.confirm()
        await reader.operation?.value
        try FileManager.default.removeItem(at: account)
        reader.refreshAccess()
        await reader.operation?.value
        #expect(reader.issue == .signIn && reader.connection == nil)
    }
}
