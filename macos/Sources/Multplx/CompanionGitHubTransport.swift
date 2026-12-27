import Foundation

struct GitHubResponse: Sendable {
    let code: Int
    let payload: Data
    var headers: [String: String] = [:]
}

protocol GitHubTransport: Sendable {
    func send(_ request: URLRequest) async throws -> GitHubResponse
}

final class GitHubTransportSession: NSObject, URLSessionTaskDelegate, GitHubTransport {
    private let limit: Int

    init(limit: Int = 4 * 1024 * 1024) {
        self.limit = limit
        super.init()
    }

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: config)
    }()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }

    func send(_ request: URLRequest) async throws -> GitHubResponse {
        let (bytes, response) = try await session.bytes(for: request, delegate: self)
        guard let response = response as? HTTPURLResponse, response.url == request.url,
              response.expectedContentLength <= limit else { throw GitHubError.invalid }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw GitHubError.invalid }
            data.append(byte)
        }
        var headers: [String: String] = [:]
        for name in ["etag", "link", "retry-after", "x-ratelimit-reset", "x-ratelimit-remaining",
                     "x-github-sso", "x-github-enterprise-version"] {
            headers[name] = response.value(forHTTPHeaderField: name)
        }
        return GitHubResponse(code: response.statusCode, payload: data, headers: headers)
    }
}

/// One connection per explicit registration and login. No caller-provided HTTP method, host or resource path.
actor GitHubAPI {
    enum Resource: Sendable {
        case organizations, accessible
        case repositories(UInt64), open(GitHubRepository)
        case profile, installations, pull(GitHubPull), checks(GitHubPull, String), statuses(GitHubPull, String), reviews(GitHubPull)
        case files(GitHubPull), conversation(GitHubPull), inline(GitHubPull)
        func url(_ site: GitHubSite, page: Int?) throws -> URL {
            let path: String
            var query: [URLQueryItem] = []
            if let page {
                query = [.init(name: "per_page", value: "100"), .init(name: "page", value: String(page))]
            }
            switch self {
            case .repositories(let installation):
                path = "user/installations/\(installation)/repositories"
            case .open(let repo):
                guard repo.site == site else { throw GitHubError.configuration }
                path = "repos/\(repo.name)/pulls"
                query = [.init(name: "state", value: "open"), .init(name: "per_page", value: "30")]
            case .profile: path = "user"
            case .organizations: path = "user/orgs"
            case .accessible: path = "user/repos"
            case .installations: path = "user/installations"
            case .pull(let pr), .reviews(let pr), .files(let pr), .conversation(let pr), .inline(let pr):
                guard site == pr.site else { throw GitHubError.configuration }
                let pull = "repos/\(pr.repo)/pulls/\(pr.number)"
                switch self {
                case .reviews: path = pull + "/reviews"
                case .files: path = pull + "/files"
                case .inline: path = pull + "/comments"
                case .conversation: path = "repos/\(pr.repo)/issues/\(pr.number)/comments"
                default: path = pull
                }
            case .checks(let pr, let sha), .statuses(let pr, let sha):
                guard site == pr.site, sha.range(of: "^[a-f0-9]{40}$", options: .regularExpression) != nil else {
                    throw GitHubError.invalid
                }
                let prefix = "repos/\(pr.repo)/commits/\(sha)"
                if case .checks = self {
                    path = prefix + "/check-runs"
                    query.append(.init(name: "filter", value: "latest"))
                } else { path = prefix + "/status" }
            }
            let url = site.api.appending(path: path)
            return query.isEmpty ? url : url.appending(queryItems: query)
        }
    }

    nonisolated let registration: GitHubRegistration
    private let transport: any GitHubTransport
    private let now: @Sendable () -> Date
    private let pause: @Sendable (Int) async throws -> Void
    private var until: Date?
    private var cache: [URL: GitHubResponse] = [:]
    private var cacheOwner: GitHubAccount?

    init(_ registration: GitHubRegistration, transport: any GitHubTransport = GitHubTransportSession(),
         now: @escaping @Sendable () -> Date = { Date() },
         pause: @escaping @Sendable (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.registration = registration
        self.transport = transport
        self.now = now
        self.pause = pause
    }

    func clear() {
        cache.removeAll()
        cacheOwner = nil
    }

    private func run(_ request: URLRequest) async throws -> GitHubResponse {
        try Task.checkCancellation()
        if let until, now() < until { throw GitHubError.rate(until) }
        let reply: GitHubResponse
        do { reply = try await transport.send(request) }
        catch let error as GitHubError { throw error }
        catch { throw GitHubError.offline }
        try Task.checkCancellation()
        let headers = reply.headers
        if headers["x-github-sso"] != nil { throw GitHubError.sso }
        if reply.code == 429 || headers["retry-after"] != nil || headers["x-ratelimit-remaining"] == "0"
            || (reply.code == 403 && String(decoding: reply.payload.prefix(512), as: UTF8.self)
                .localizedCaseInsensitiveContains("rate limit")) {
            let reset = headers["x-ratelimit-remaining"] == "0" ? Double(headers["x-ratelimit-reset"] ?? "") : nil
            let interval = max(Double(headers["retry-after"] ?? "") ?? 0, (reset ?? 0) - now().timeIntervalSince1970)
            let date = now().addingTimeInterval(interval.isFinite && interval > 0 ? interval : 60)
            until = date
            if reply.code >= 400 { throw GitHubError.rate(date) }
        }
        switch reply.code {
        case 200, 304: return reply
        case 401: throw GitHubError.signIn
        case 403: throw GitHubError.denied
        case 404: throw GitHubError.missing
        case 500...599: throw GitHubError.offline
        default: throw GitHubError.invalid
        }
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let decoded = try? decoder.decode(T.self, from: data) else { throw GitHubError.invalid }
        return decoded
    }

    func get<T: Decodable>(_ resource: Resource, token: String?, page: Int? = nil) async throws -> (T, Bool) {
        let url = try resource.url(registration.site, page: page)
        var request = URLRequest(url: url)
        guard registration.usesCLI == (token == nil) else { throw GitHubError.configuration }
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue(cache[url]?.headers["etag"], forHTTPHeaderField: "If-None-Match")
        var response = try await run(request)
        if registration.site.kind == .server,
           response.headers["x-github-enterprise-version"]?.isEmpty != false {
            throw GitHubError.server
        }
        if response.code == 304 {
            guard let cached = cache[url] else { throw GitHubError.invalid }
            response = cached
        }
        let result: T = try decode(response.payload)
        if cacheOwner != nil, response.headers["etag"] != nil, response.payload.count <= 256 * 1024 {
            if cache.count >= 48 { cache.removeAll() }
            cache[url] = response
        }
        return (result, response.headers["link"]?.contains("rel=\"next\"") == true)
    }

    func setOwner(_ account: GitHubAccount) throws {
        guard account.registration == registration else { throw GitHubError.configuration }
        if cacheOwner != account { clear() }
        cacheOwner = account
    }

    private struct Authorization: Decodable {
        let error, deviceCode, userCode, verificationUri, accessToken, refreshToken, tokenType: String?
        let expiresIn, interval, refreshTokenExpiresIn: Int?
    }

    private func authorize(_ fields: [String: String]) async throws -> Authorization {
        guard !registration.usesCLI else { throw GitHubError.configuration }
        let route = fields.isEmpty ? "login/device/code" : "login/oauth/access_token"
        var request = URLRequest(url: registration.site.origin.appending(path: route))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body = fields
        body["client_id"] = registration.client
        request.httpBody = try JSONEncoder().encode(body)
        return try decode(try await run(request).payload)
    }

    private func pair(_ reply: Authorization) throws -> GitHubTokens {
        guard let token = reply.accessToken, token.range(of: #"^ghu_[a-zA-Z0-9_]+$"#, options: .regularExpression) != nil,
              reply.tokenType?.lowercased() == "bearer" else { throw GitHubError.signIn }
        if let seconds = reply.expiresIn {
            guard seconds > 0, let refresh = reply.refreshToken, refresh.hasPrefix("ghr_"),
                  let life = reply.refreshTokenExpiresIn, life > 0 else { throw GitHubError.signIn }
            return GitHubTokens(access: token, expires: now().addingTimeInterval(Double(seconds)),
                                refresh: refresh, refreshExpires: now().addingTimeInterval(Double(life)))
        }
        return GitHubTokens(access: token)
    }

    func device(show: @Sendable (String, URL) async -> Void) async throws -> GitHubTokens {
        let grant = try await authorize([:])
        let expected = registration.site.origin.appending(path: "login/device")
        guard let code = grant.userCode,
              code.range(of: #"^[A-Z0-9]{4}-[A-Z0-9]{4}$"#, options: .regularExpression) != nil,
              let device = grant.deviceCode, !device.isEmpty, grant.verificationUri == expected.absoluteString,
              let life = grant.expiresIn, (1...3600).contains(life) else { throw GitHubError.device }
        let end = now().addingTimeInterval(Double(life))
        var delay = min(3600, max(grant.interval ?? 5, 1))
        await show(code, expected)
        while now() < end {
            try await pause(delay)
            guard now() < end else { break }
            let reply = try await authorize(["device_code": device, "grant_type": "urn:ietf:params:oauth:grant-type:device_code"])
            switch reply.error {
            case nil: return try pair(reply)
            case "authorization_pending": continue
            case "slow_down": delay = max(delay + 5, min(3600, reply.interval ?? 0))
            case "expired_token": throw GitHubError.expired
            case "access_denied": throw GitHubError.denied
            default: throw GitHubError.device
            }
        }
        throw GitHubError.expired
    }

    func renew(_ pair: GitHubTokens) async throws -> GitHubTokens {
        guard let token = pair.refresh, let expiry = pair.refreshExpires, expiry > now() else { throw GitHubError.signIn }
        let refreshed = try await authorize(["refresh_token": token, "grant_type": "refresh_token"])
        guard refreshed.error == nil, refreshed.refreshToken != nil, refreshed.refreshToken != token,
              refreshed.expiresIn != nil else { throw GitHubError.signIn }
        return try self.pair(refreshed)
    }
}
