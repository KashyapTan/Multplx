import Foundation

/// The CLI owns its credentials. Discovery and GET never change the active
/// account. Only an explicit user action may request browser login or switch.
struct GitHubCLI: GitHubTransport {
    let site: GitHubSite
    let executable: URL
    let environment: [String: String]

    static func installed(_ site: GitHubSite) throws -> Self {
        #if MULTPLX_UI_TESTS
        // Signed UI fixtures must never discover the desktop owner's accounts.
        guard GitHubFixture.enabled else { throw GitHubError.cliMissing }
        return Self(site: site, executable: URL(filePath: "/dev/null"), environment: [:])
        #else
        let profile = GitHubCLIProfile()
        let home = profile.home
        let locations = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", home.appending(path: ".local/bin/gh").path,
                         "/opt/local/bin/gh"]
        guard let path = locations.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw GitHubError.cliMissing
        }
        return Self(site: site, executable: URL(filePath: path).resolvingSymlinksInPath(), environment: profile.environment)
        #endif
    }

    struct PullWrite {
        let method, endpoint: String
        let body: Data
        init(_ action: PullAction, key: GitHubSnapshot.Key) throws {
            guard key.account.registration.usesCLI, key.account.registration.site == key.pull.site,
                  key.sha.count == 40, key.sha.allSatisfy({ $0.isHexDigit && $0.isASCII }) else {
                throw GitHubError.configuration
            }
            let route = "repos/\(key.pull.repo)/pulls/\(key.pull.number)/"
            let fields: [String: String]
            switch action {
            case .approve(let note):
                guard note.utf8.count <= 16_384 else { throw GitHubError.invalid }
                method = "POST"
                endpoint = route + "reviews"
                var review = ["event": "APPROVE", "commit_id": key.sha]
                if !note.isEmpty { review["body"] = note }
                fields = review
            case .merge(let strategy):
                guard ["merge", "squash", "rebase"].contains(strategy) else { throw GitHubError.invalid }
                method = "PUT"
                endpoint = route + "merge"
                fields = ["sha": key.sha, "merge_method": strategy]
            case .update:
                method = "PUT"
                endpoint = route + "update-branch"
                fields = ["expected_head_sha": key.sha]
            }
            body = try JSONEncoder().encode(fields)
        }
    }

    func submit(_ action: PullAction, key: GitHubSnapshot.Key) async throws {
        guard site == key.pull.site else { throw GitHubError.configuration }
        let command = try PullWrite(action, key: key)
        let (status, data) = try await run(.submit(site, command))
        let reply = try Self.response(data, status: status)
        switch reply.code {
        case 200...299:
            if case .merge = action {
                struct Merge: Decodable { let merged: Bool }
                guard try JSONDecoder().decode(Merge.self, from: reply.payload).merged else { throw GitHubError.denied }
            }
        case 409, 422: throw GitHubError.moved
        case 401: throw GitHubError.signIn
        default: throw GitHubError.denied
        }
    }

    private enum Command {
        case get(GitHubSite, String)
        case submit(GitHubSite, PullWrite)
        case login(GitHubSite)
        case statusHelp
        case status(json: Bool, noRefresh: Bool)
        case activate(GitHubCLIAccount)

        var arguments: [String] {
            switch self {
            case .statusHelp:
                ["auth", "status", "--help"]
            case .status(let json, let noRefresh):
                ["auth", "status"] + (noRefresh ? ["--no-refresh"] : []) + (json ? ["--json", "hosts"] : [])
            case .activate(let account):
                ["auth", "switch", "--hostname", account.site.host, "--user", account.login]
            case .submit(let site, let write):
                ["api", "--hostname", site.host, "--method", write.method, "--input", "-", "--include", write.endpoint]
            case .get(let site, let endpoint):
                ["api", "--hostname", site.host, "--method", "GET", "--include", endpoint]
            case .login(let site):
                ["auth", "login", "--hostname", site.host, "--web", "--skip-ssh-key"]
            }
        }
    }

    func accounts() async throws -> [GitHubCLIAccount] {
        let (code, help) = try await run(.statusHelp)
        guard code == 0 else { throw GitHubError.cliStatus }
        let options = Set(String(decoding: help, as: UTF8.self).split(whereSeparator: \.isWhitespace))
        let json = options.contains("--json")
        let (status, data) = try await run(.status(json: json, noRefresh: options.contains("--no-refresh")))
        guard status == 0 || status == 1 else { throw GitHubError.cliStatus }
        // One invalid login can give legacy gh a nonzero exit for the entire list.
        return try json ? GitHubCLIAccount.decode(data) : GitHubCLIAccount.legacy(data)
    }

    func activate(_ account: GitHubCLIAccount) async throws {
        guard account.site == site, !account.active, account.state == .success,
              GitHubCLIAccount.valid(login: account.login) else { throw GitHubError.configuration }
        let (status, _) = try await run(.activate(account))
        guard status == 0 else { throw GitHubError.cliSwitch }
    }

    func send(_ request: URLRequest) async throws -> GitHubResponse {
        let prefix = site.api.absoluteString + "/"
        guard request.httpMethod == "GET", request.httpBody == nil,
              request.value(forHTTPHeaderField: "Authorization") == nil,
              let url = request.url?.absoluteString, url.hasPrefix(prefix) else { throw GitHubError.configuration }
        let endpoint = String(url.dropFirst(prefix.count))
        guard Self.supports(endpoint) else { throw GitHubError.configuration }
        let (status, output) = try await run(.get(site, endpoint))
        if status == 4 { throw GitHubError.signIn }
        return try Self.response(output, status: status)
    }

    private static func supports(_ endpoint: String) -> Bool {
        let path = endpoint.prefix { $0 != "?" }
        if path == "user" { return true }
        let fields = path.split(separator: "/", omittingEmptySubsequences: false)
        guard fields.first == "repos", fields.count >= 4,
              GitHubRepository.valid(owner: fields[1], name: fields[2]) else { return false }
        switch fields[3] {
        case "pulls", "issues":
            let pulls = fields[3] == "pulls"
            if fields.count == 4 { return pulls }
            guard let number = Int(fields[4]), number > 0, String(number) == fields[4] else { return false }
            if fields.count == 5 { return pulls }
            guard fields.count == 6 else { return false }
            if pulls && fields[5] == "reviews" { return true }
            // Only the paginated reader routes. No issue details, raw
            // files, redirects supplied by content, or unbounded query options.
            guard fields[5] == "comments" || fields[5] == (pulls ? "files" : "timeline") else { return false }
            return (1...3).contains { endpoint == "\(path)?per_page=100&page=\($0)" }
        case "commits":
            return fields.count == 6 && ["status", "check-runs"].contains(String(fields[5]))
                && fields[4].range(of: #"^[a-f0-9]{40}\z"#, options: .regularExpression) != nil
        default: return false
        }
    }

    /// gh api --include emits the response status and headers before the body.
    /// Only expose the headers used by the reader. Never follow pagination URLs.
    static func response(_ output: Data, status: Int32) throws -> GitHubResponse {
        guard let split = output.range(of: Data("\r\n\r\n".utf8)) ?? output.range(of: Data("\n\n".utf8)),
              split.lowerBound < 65_536 else { throw status == 0 ? GitHubError.invalid : GitHubError.offline }
        let lines = String(decoding: output[..<split.lowerBound], as: UTF8.self).split(whereSeparator: \.isNewline)
        guard let first = lines.first, first.hasPrefix("HTTP/"),
              let field = first.split(separator: " ").dropFirst().first, let code = Int(field),
              status == 0 || code >= 400 else { throw GitHubError.invalid }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let index = line.firstIndex(of: ":") else { continue }
            let key = line[..<index].lowercased()
            if ["link", "retry-after", "x-ratelimit-reset", "x-ratelimit-remaining",
                "x-github-sso", "x-github-enterprise-version"].contains(key) {
                headers[key] = line[line.index(after: index)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return GitHubResponse(code: code, payload: Data(output[split.upperBound...]), headers: headers)
    }

    typealias ShowCode = @Sendable (String, URL) async -> Void

    func login(show: @escaping ShowCode) async throws {
        let (status, _) = try await run(.login(site), show: show)
        guard status == 0 else { throw GitHubError.cliFailed }
    }

    static func code(_ output: Data, for device: URL) -> String? {
        let text = String(decoding: output, as: UTF8.self)
        guard text.split(whereSeparator: \.isWhitespace).contains(Substring(device.absoluteString)),
              let match = text.range(of: #"(?<=one-time code: )[A-Z0-9]{4}-[A-Z0-9]{4}\b"#,
                                     options: .regularExpression) else { return nil }
        return String(text[match])
    }

    private func run(_ command: Command, show: ShowCode? = nil) async throws -> (Int32, Data) {
        try Task.checkCancellation()
        #if MULTPLX_UI_TESTS
        if executable.path == "/dev/null" {
            guard GitHubFixture.enabled else { throw GitHubError.cliMissing }
            return try await GitHubFixture.shared.result(command.arguments)
        }
        #endif
        let process = Process()
        let pipe = Pipe()
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw GitHubError.cliFailed }
        process.executableURL = executable
        process.arguments = command.arguments
        process.currentDirectoryURL = URL(filePath: "/")
        process.environment = environment
        // An anonymous file keeps the review off argv and avoids blocking on a full stdin pipe.
        var input: UnsafeMutablePointer<FILE>?
        defer { if let input { fclose(input) } }
        if case .submit(_, let write) = command {
            input = tmpfile()
            guard let input else { throw GitHubError.cliFailed }
            let handle = FileHandle(fileDescriptor: fileno(input), closeOnDealloc: false)
            try handle.write(contentsOf: write.body)
            try handle.seek(toOffset: 0)
            process.standardInput = handle
        } else { process.standardInput = FileHandle.nullDevice }
        process.standardOutput = pipe
        // Only legacy status emits account rows on stderr. Never merge CLI
        // diagnostics into the structured response or forward them to the UI.
        if case .status(json: false, _) = command { process.standardError = pipe }
        else { process.standardError = show == nil ? FileHandle.nullDevice : pipe }
        do { try process.run() } catch { throw GitHubError.cliMissing }
        defer { if process.isRunning { process.terminate() } }

        let timeout = ContinuousClock.now.advanced(by: .seconds(show == nil ? 30 : 960))
        let device = site.origin.appending(path: "login/device")
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var shown = false
        while ContinuousClock.now < timeout {
            try Task.checkCancellation()
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                output.append(contentsOf: buffer.prefix(count))
                guard output.count <= (show == nil ? 4 * 1024 * 1024 : 65_536) else { throw GitHubError.invalid }
                if let show, !shown, let code = Self.code(output, for: device) {
                    shown = true
                    await show(code, device)
                }
            } else if count == 0 && !process.isRunning {
                return (process.terminationStatus, output)
            } else if count == -1 && errno != EAGAIN && errno != EINTR {
                throw GitHubError.cliFailed
            } else {
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        throw show == nil ? GitHubError.offline : GitHubError.expired
    }
}
