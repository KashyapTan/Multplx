import Foundation

/// Status is a hint for the picker, never authorization to read a repository.
/// Only the host, login and status are decoded. An invalid row or host must
/// not discard a healthy sibling in the same CLI response.
struct GitHubCLIAccount: Identifiable, Equatable, Sendable {
    enum State: String, Sendable {
        case success, error, timeout
        case expired = "refresh_expired"
    }

    let site: GitHubSite
    let login: String
    var active: Bool
    let state: State
    var id: String { site.host + "/" + login.lowercased() }
    var label: String { login.isEmpty ? site.host : "@\(login) · \(site.host)" }

    static func valid(login: String) -> Bool {
        login.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,99}\z"#, options: .regularExpression) != nil
    }

    private struct Status: Decodable {
        let hosts: [String: Host]
        struct Host: Decodable {
            let entries: [Entry]
            init(from decoder: Decoder) throws {
                var rows: [Entry] = []
                if var array = try? decoder.unkeyedContainer() {
                    while !array.isAtEnd {
                        let next = try array.superDecoder()
                        if let row = try? Entry(from: next) { rows.append(row) }
                    }
                }
                entries = rows
            }
        }
        struct Entry: Decodable {
            let host: String?
            let login: String
            let active: Bool
            let state: String
        }
    }

    static func decode(_ data: Data) throws -> [Self] {
        guard let status = try? JSONDecoder().decode(Status.self, from: data) else { throw GitHubError.cliStatus }
        var result: [Self] = []
        for (host, group) in status.hosts {
            guard let site = try? GitHubSite(host), host.lowercased() == site.host else { continue }
            for entry in group.entries {
                guard (entry.host?.lowercased() ?? site.host) == site.host,
                      valid(login: entry.login) || (entry.login.isEmpty && entry.state != "success") else { continue }
                result.append(Self(site: site, login: entry.login, active: entry.active,
                                   state: State(rawValue: entry.state) ?? .error))
            }
        }
        if result.isEmpty && !status.hosts.isEmpty { throw GitHubError.cliStatus }
        return ordered(result)
    }

    /// Older releases have no JSON status. Only recognize CLI account lines,
    /// ignoring additional output. A pre-multi-account CLI uses "as <login>".
    static func legacy(_ data: Data) throws -> [Self] {
        let text = String(decoding: data, as: UTF8.self)
        var result: [Self] = []
        let pattern = try NSRegularExpression(
            pattern: #"^(?:[✓✔X✗]\s+)?(Logged in to|Failed to log in to|Timeout trying to log in to) ([A-Za-z0-9.-]+) (as|account) ([A-Za-z0-9_.-]+)(?:\s|$)"#)
        for line in text.split(whereSeparator: \.isNewline) {
            let row = line.trimmingCharacters(in: .whitespaces)
            if row == "- Active account: true", !result.isEmpty {
                result[result.count - 1].active = true
                continue
            }
            guard let match = pattern.firstMatch(in: row, range: NSRange(row.startIndex..., in: row)) else { continue }
            func field(_ n: Int) -> String { (row as NSString).substring(with: match.range(at: n)) }
            guard let site = try? GitHubSite(field(2)), valid(login: field(4)) else { continue }
            let state: State = field(1).hasPrefix("Logged") ? .success : field(1).hasPrefix("Timeout") ? .timeout : .error
            result.append(Self(site: site, login: field(4), active: field(3) == "as", state: state))
        }
        guard !result.isEmpty || text.contains("not logged into any GitHub hosts") else { throw GitHubError.cliStatus }
        return ordered(result)
    }

    private static func ordered(_ accounts: [Self]) -> [Self] {
        var seen = Set<String>()
        return accounts.sorted { a, b in
            if a.site.kind != b.site.kind && (a.site.kind == .cloud || b.site.kind == .cloud) {
                return a.site.kind == .cloud
            }
            if a.site != b.site { return a.site.host < b.site.host }
            if a.active != b.active { return a.active }
            return a.id < b.id
        }.filter { seen.insert($0.id).inserted }
    }
}
