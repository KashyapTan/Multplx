import Foundation

enum GitHubError: Error, Equatable, LocalizedError {
    case configuration, device, expired, denied, signIn, keychain, server, missing, sso
    case cliMissing, cliLogin, cliFailed, cliStatus, cliSwitch, selection
    case privileges, installation, invalid, offline, moved, rate(Date)

    var errorDescription: String? {
        switch self {
        case .cliMissing: "Install GitHub CLI, then refresh to find your accounts."
        case .cliStatus: "Couldn’t check GitHub CLI accounts. Refresh or add a host manually."
        case .cliSwitch: "Couldn’t switch accounts. Check the active account in GitHub CLI and refresh."
        case .cliLogin: "GitHub CLI needs a sign-in for this host. Check your active account or continue in the browser."
        case .cliFailed: "GitHub CLI couldn’t complete sign-in. Check your network and organization policy, then retry."
        case .selection: "Select this repository in GitHub settings to read pull requests."
        case .configuration: "Enter the registered client ID and an exact HTTPS GitHub origin."
        case .device: "Ask your administrator to enable device authorization for the read-only GitHub App."
        case .expired: "The device code expired. Start sign-in again."
        case .denied: "GitHub denied access. Check organization approval and repository access."
        case .signIn: "Authorization expired or changed. Sign in again."
        case .keychain: "Couldn’t access the private Keychain. Check app signing and unlock your Mac."
        case .server: "Check your Enterprise Server version and API availability with your administrator."
        case .missing: "Resource missing or private. Check your installation, permissions and SSO."
        case .sso: "Start a SAML session with your organization and reauthorize the app."
        case .privileges: "Use a GitHub App limited to read-only Metadata, Pull requests, Checks and Commit statuses."
        case .installation: "Install the reader on selected repositories with your administrator’s permission."
        case .invalid: "GitHub returned unexpected data. Check the host, proxy and app registration."
        case .offline: "Couldn’t reach GitHub. Check the network, VPN and certificate trust."
        case .moved: "The PR head changed during refresh. Refresh again for the new commit."
        case .rate(let time): "GitHub rate limited requests. Retry after \(time.formatted())."
        }
    }
}

struct GitHubSite: Hashable, Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case cloud = "GitHub.com"
        case regional = "Enterprise Cloud · data residency"
        case server = "Enterprise Server"
    }

    let kind: Kind
    let origin: URL
    let api: URL
    var host: String { origin.host ?? "" }

    init(_ address: String, kind: Kind? = nil) throws {
        let value = address.lowercased()
        guard let parts = URLComponents(string: value.hasPrefix("https://") ? value : "https://" + value),
              let host = parts.host, host.count <= 253, host.contains("."),
              value == host || value == "https://" + host || value == "https://" + host + "/",
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                  $0.range(of: #"^[a-z0-9](?:[a-z0-9\-]{0,61}[a-z0-9])?$"#, options: .regularExpression) != nil
              }),
              let origin = URL(string: "https://" + host) else { throw GitHubError.configuration }
        let inferred: Kind
        if host == "github.com" {
            inferred = .cloud
        } else if host.hasSuffix(".ghe.com"), host.split(separator: ".").count == 3 {
            inferred = .regional
        } else {
            guard !host.hasSuffix(".github.com"), !host.hasSuffix(".ghe.com"), host != "ghe.com" else {
                throw GitHubError.configuration
            }
            inferred = .server
        }
        guard kind == nil || inferred == kind,
              let api = URL(string: inferred == .server ? "https://\(host)/api/v3" : "https://api.\(host)") else {
            throw GitHubError.configuration
        }
        self.kind = inferred
        self.origin = origin
        self.api = api
    }
}

struct GitHubRegistration: Hashable, Sendable {
    let site: GitHubSite
    let client: String

    // CLI sessions have no client ID. They never use the app device or Keychain routes.
    var usesCLI: Bool { client.isEmpty }

    init(cli site: GitHubSite) {
        self.site = site
        client = ""
    }

    static func standard(_ site: GitHubSite, bundledClient: String?) -> Self {
        if site.kind == .cloud, let bundledClient, let app = try? Self(site: site, client: bundledClient) {
            return app
        }
        return Self(cli: site)
    }

    init(site: GitHubSite, client: String) throws {
        guard client.range(of: #"^[a-zA-Z0-9._-]{6,128}$"#, options: .regularExpression) != nil,
              !client.hasPrefix("gh"), !client.hasPrefix("github_pat_"),
              client.rangeOfCharacter(from: .newlines) == nil else { throw GitHubError.configuration }
        self.site = site
        self.client = client
    }
}

struct GitHubPull: Hashable, Sendable {
    let site: GitHubSite
    let repo: String
    let number: Int

    var label: String { "\(site.host)/\(repo)#\(number)" }
    var url: URL { site.origin.appending(path: "\(repo)/pull/\(number)") }

    init?(_ reference: String, site: GitHubSite? = nil) {
        let value = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        let path: String
        if value.lowercased().hasPrefix("https://") {
            guard let parts = URLComponents(string: value), let host = parts.host,
                  let parsed = try? GitHubSite(host), parts.user == nil, parts.password == nil,
                  parts.port == nil, parts.percentEncodedHost == host,
                  parts.percentEncodedPath.hasPrefix("/") else { return nil }
            self.site = parsed
            path = String(parts.percentEncodedPath.dropFirst())
        } else {
            guard let site else { return nil }
            self.site = site
            path = value.replacingOccurrences(of: "#", with: "/pull/")
        }
        let fields = path.split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count >= 4, fields[2] == "pull",
              GitHubRepository.valid(owner: fields[0], name: fields[1]),
              let number = Int(fields[3]), number > 0,
              String(number) == fields[3] else { return nil }
        self.repo = "\(fields[0])/\(fields[1])".lowercased()
        self.number = number
    }

    private static let pattern = try? NSRegularExpression(
        pattern: #"(?i)(?<![a-z0-9_./@:-])(?:https://[a-z0-9.-]+/[a-z0-9_-]+/[\w.-]+/pull/|[a-z0-9_-]+/[\w.-]+#)[1-9][0-9]*(?![\w-])"#
    )

    static func ambiguous(in text: String) -> Bool {
        text.contains("#") && text.range(of: #"(?i)(?:^|\s)(?:PR\s*)?#[1-9][0-9]*\b"#, options: .regularExpression) != nil
    }

    static func links(in text: String, site: GitHubSite?) -> [Self] {
        guard text.contains("#") || text.contains("/pull/") else { return [] }
        let snippet = String(text.suffix(16_384))
        let matches = pattern?.matches(in: snippet, range: NSRange(snippet.startIndex..., in: snippet)) ?? []
        return matches.suffix(30).compactMap { match in
            guard let range = Range(match.range, in: snippet) else { return nil }
            return Self(String(snippet[range]), site: site)
        }
    }
}

struct GitHubUser: Codable, Equatable, Sendable {
    let id: UInt64
    let login: String
}

struct GitHubAccount: Hashable, Sendable {
    let registration: GitHubRegistration
    let id: UInt64
}

struct GitHubSnapshot: Equatable, Sendable {
    struct Key: Hashable, Sendable {
        let account: GitHubAccount
        let pull: GitHubPull
        let sha: String
    }

    struct Review: Equatable, Sendable {
        let name, state: String
        let commit: String?
    }

    let key: Key
    let title, state, source, destination, updated: String
    let checks, statuses: [String]
    let reviews: [Review]
    let warnings: [String]
    let observed: Date

    var change: String {
        let decisions = reviews.map { [$0.name, $0.state, $0.commit ?? ""].joined(separator: "\u{1}") }
        return ([key.sha, state, title, source, destination] + checks.sorted() + statuses.sorted()
                + decisions.sorted() + warnings.sorted()).joined(separator: "\u{0}")
    }
}

/// Only a normalized, credential-free host/owner/repository from the checkout.
struct GitHubRepository: Hashable, Sendable {
    let site: GitHubSite
    let name: String

    static func valid(owner: Substring, name: Substring) -> Bool {
        owner.range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]{0,99}\z"#, options: .regularExpression) != nil
            && name.range(of: #"^[A-Za-z0-9._-]{1,100}\z"#, options: .regularExpression) != nil
            && ![".", ".."].contains(name)
    }

    init?(_ origin: String) {
        let parts = origin.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, let site = try? GitHubSite(String(parts[0])),
              Self.valid(owner: parts[1], name: parts[2]), site.host == parts[0],
              origin == origin.lowercased() else { return nil }
        self.site = site
        self.name = "\(parts[1])/\(parts[2])"
    }
}

struct GitHubOpenPulls: Sendable {
    struct Item: Identifiable, Sendable {
        let id: GitHubPull
        let title: String
    }

    let account: GitHubAccount
    let repository: GitHubRepository
    let items: [Item]
    let more: Bool
    let observed: Date
}

struct GitHubAccess: Equatable, Sendable {
    var organizations: [String] = []
    var repositories: [GitHubRepository] = []
    var warnings: [String] = []
}

/// Keep GH_TOKEN, GH_HOST, browser overrides, debug logs and unrelated provider
/// settings out of the CLI. Sign-in is always scoped to the chosen host.
struct GitHubCLIProfile {
    let home: URL
    let environment: [String: String]

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         source: [String: String] = ProcessInfo.processInfo.environment) {
        self.home = home
        var env = ["HOME": home.path, "GH_PROMPT_DISABLED": "1", "NO_COLOR": "1", "LANG": "en_US.UTF-8",
                   "GH_NO_UPDATE_NOTIFIER": "1", "GH_NO_EXTENSION_UPDATE_NOTIFIER": "1"]
        for name in ["HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "no_proxy",
                     "SSL_CERT_FILE", "SSL_CERT_DIR", "XDG_CONFIG_HOME", "GH_CONFIG_DIR"] {
            env[name] = source[name]
        }
        environment = env
    }
}
