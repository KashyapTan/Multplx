import Foundation

extension GitHubAPI {
    private struct Installations: Decodable {
        struct Entry: Decodable {
            let account: GitHubUser?
            let permissions: [String: String]
            let repositorySelection, suspendedAt, appSlug: String?
            let appId: UInt64
        }
        let installations: [Entry]
    }

    struct Identity: Equatable, Sendable {
        let user: GitHubUser
        let app: String
        let appID: UInt64
    }

    func verify(_ token: String, owner: String? = nil, expected: GitHubAccount? = nil) async throws -> Identity {
        if let expected { try setOwner(expected) } else { clear() }
        let (user, _): (GitHubUser, Bool) = try await get(.profile, token: token)
        guard user.id > 0, !user.login.isEmpty, expected == nil || user.id == expected?.id else { throw GitHubError.signIn }
        var installations: [Installations.Entry] = []
        for page in 1...3 {
            let (batch, more): (Installations, Bool) = try await get(.installations, token: token, page: page)
            installations += batch.installations
            if !more { break }
            if page == 3 { throw GitHubError.privileges }
        }
        guard let first = installations.first, let slug = first.appSlug else { throw GitHubError.installation }
        let allowed = ["checks": "read", "pull_requests": "read", "statuses": "read", "metadata": "read"]
        guard installations.allSatisfy({
            $0.appId == first.appId && $0.permissions == allowed && $0.repositorySelection == "selected"
        }) else { throw GitHubError.privileges }
        guard installations.contains(where: {
            $0.suspendedAt == nil && (owner == nil || $0.account?.login.lowercased() == owner)
        }) else { throw GitHubError.installation }
        return Identity(user: user, app: slug, appID: first.appId)
    }

    private struct Metadata: Decodable {
        struct Branch: Decodable {
            struct Repository: Decodable { let fullName: String }
            let sha, ref: String
            let repo: Repository?
        }
        let title, state, updatedAt: String
        let number: Int
        let draft, merged: Bool
        let base, head: Branch
    }
    private struct Checks: Decodable {
        struct Run: Decodable {
            let name, status, headSha: String
            let conclusion: String?
        }
        let checkRuns: [Run]
    }
    private struct Statuses: Decodable {
        struct Status: Decodable { let context, state: String }
        let sha: String
        let statuses: [Status]
    }
    private struct Review: Decodable {
        let user: GitHubUser?
        let state: String
        let commitId: String?
    }

    private func metadata(_ pull: GitHubPull, _ token: String) async throws -> Metadata {
        let (pr, _): (Metadata, Bool) = try await get(.pull(pull), token: token)
        guard pr.number == pull.number, pr.base.repo?.fullName.lowercased() == pull.repo,
              ["open", "closed"].contains(pr.state),
              pr.head.sha.range(of: "^[a-f0-9]{40}$", options: .regularExpression) != nil else { throw GitHubError.invalid }
        return pr
    }

    private func collect<Item>(_ label: String, warnings: inout [String],
                               page: (Int) async throws -> ([Item], Bool)) async throws -> [Item] {
        var list: [Item] = []
        for index in 1...3 {
            do {
                let (items, more) = try await page(index)
                list += items
                if !more { break }
                if index == 3 { warnings.append("\(label) truncated") }
            } catch GitHubError.missing {
                warnings.append("\(label) unavailable or private")
                break
            }
        }
        return list
    }

    func read(_ pull: GitHubPull, account: GitHubAccount, identity: Identity, token: String) async throws -> GitHubSnapshot {
        guard pull.site == registration.site, let owner = pull.repo.split(separator: "/").first else {
            throw GitHubError.configuration
        }
        let verified = try await verify(token, owner: String(owner), expected: account)
        guard verified == identity else { throw GitHubError.signIn }
        let first = try await metadata(pull, token)
        let sha = first.head.sha
        var warnings: [String] = []
        if first.head.repo == nil { warnings.append("Source repository unavailable") }
        let checks: [String] = try await collect("Checks", warnings: &warnings) { page in
            let (batch, more): (Checks, Bool) = try await get(.checks(pull, sha), token: token, page: page)
            guard batch.checkRuns.allSatisfy({ $0.headSha == sha }) else { throw GitHubError.moved }
            return (batch.checkRuns.map { "\($0.name) · \($0.conclusion ?? $0.status)" }, more)
        }
        let statuses: [String] = try await collect("Commit statuses", warnings: &warnings) { page in
            let (batch, more): (Statuses, Bool) = try await get(.statuses(pull, sha), token: token, page: page)
            guard batch.sha == sha else { throw GitHubError.moved }
            return (batch.statuses.map { "\($0.context) · \($0.state)" }, more)
        }
        let reviews: [GitHubSnapshot.Review] = try await collect("Reviews", warnings: &warnings) { page in
            let (batch, more): ([Review], Bool) = try await get(.reviews(pull), token: token, page: page)
            return (batch.filter { $0.state != "PENDING" }.map {
                .init(name: $0.user?.login ?? "Unknown", state: $0.state, commit: $0.commitId)
            }, more)
        }
        let last = try await metadata(pull, token)
        guard last.head.sha == sha else { throw GitHubError.moved }
        let state = last.merged ? "Merged" : last.state == "closed" ? "Closed" : last.draft ? "Draft" : "Open"
        return GitHubSnapshot(key: .init(account: account, pull: pull, sha: sha), title: last.title, state: state,
                              source: last.head.ref, destination: last.base.ref, updated: last.updatedAt,
                              checks: checks, statuses: statuses, reviews: reviews, warnings: warnings, observed: Date())
    }
}
