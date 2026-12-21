import Foundation

/// The CLI owns its credentials. Only a validated GET or explicit browser login
/// may reach the executable. Never invoke a shell, read a token or log output.
struct GitHubCLI: GitHubTransport {
    let site: GitHubSite
    let executable: URL
    let environment: [String: String]

    static func installed(_ site: GitHubSite) throws -> Self {
        let profile = GitHubCLIProfile()
        let home = profile.home
        let locations = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", home.appending(path: ".local/bin/gh").path,
                         "/opt/local/bin/gh"]
        guard let path = locations.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw GitHubError.cliMissing
        }
        return Self(site: site, executable: URL(filePath: path).resolvingSymlinksInPath(), environment: profile.environment)
    }

    private enum Command {
        case get(GitHubSite, String)
        case login(GitHubSite)

        var arguments: [String] {
            switch self {
            case .get(let site, let endpoint):
                ["api", "--hostname", site.host, "--method", "GET", "--include", endpoint]
            case .login(let site):
                ["auth", "login", "--hostname", site.host, "--web", "--skip-ssh-key"]
            }
        }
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
        if ["user", "user/orgs", "user/repos"].contains(String(path)) { return true }
        let fields = path.split(separator: "/", omittingEmptySubsequences: false)
        guard fields.first == "repos", fields.count >= 4,
              GitHubRepository.valid(owner: fields[1], name: fields[2]) else { return false }
        switch fields[3] {
        case "pulls":
            if fields.count == 4 { return true }
            return (fields.count == 5 || (fields.count == 6 && fields[5] == "reviews"))
                && (Int(fields[4]) ?? 0) > 0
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
        let process = Process()
        let pipe = Pipe()
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw GitHubError.cliFailed }
        process.executableURL = executable
        process.arguments = command.arguments
        process.currentDirectoryURL = URL(filePath: "/")
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        if show != nil { process.standardError = pipe } else { process.standardError = FileHandle.nullDevice }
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
