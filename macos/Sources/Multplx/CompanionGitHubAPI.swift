import Foundation

extension GitHubAPI {
    private struct Installations: Decodable {
        struct Entry: Decodable {
            let id: UInt64?
            let account: GitHubUser?
            let permissions: [String: String]
            let repositorySelection, suspendedAt, appSlug, targetType: String?
            let appId: UInt64
        }
        let installations: [Entry]
    }

    struct Identity: Equatable, Sendable {
        let user: GitHubUser
        let app: String
        let appID: UInt64?
    }

    func verify(_ token: String?, expected: GitHubAccount? = nil,
                repository: GitHubRepository? = nil) async throws -> Identity {
        if let repository, repository.site != registration.site { throw GitHubError.configuration }
        let owner = repository?.name.split(separator: "/").first.map(String.init)
        if let expected { try setOwner(expected) } else { clear() }
        let (user, _): (GitHubUser, Bool) = try await get(.profile, token: token)
        guard user.id > 0, !user.login.isEmpty, expected == nil || user.id == expected?.id else { throw GitHubError.signIn }
        if registration.usesCLI {
            guard GitHubCLIAccount.valid(login: user.login) else { throw GitHubError.signIn }
            return Identity(user: user, app: "GitHub CLI", appID: nil)
        }
        let installations = try await approvedInstallations(token)
        guard let first = installations.first, let slug = first.appSlug else { throw GitHubError.installation }
        if let repository {
            guard let id = installations.first(where: { $0.account?.login.lowercased() == owner })?.id, id > 0 else {
                throw GitHubError.installation
            }
            try await verifySelection(id, repository: repository, token: token)
        }
        return Identity(user: user, app: slug, appID: first.appId)
    }

    private func approvedInstallations(_ token: String?) async throws -> [Installations.Entry] {
        var installations: [Installations.Entry] = []
        for page in 1...3 {
            let (batch, more): (Installations, Bool) = try await get(.installations, token: token, page: page)
            installations += batch.installations
            if !more { break }
            if page == 3 { throw GitHubError.privileges }
        }
        guard let first = installations.first else { throw GitHubError.installation }
        let allowed = ["checks": "read", "pull_requests": "read", "statuses": "read", "metadata": "read"]
        guard installations.allSatisfy({
            $0.appId == first.appId && $0.permissions == allowed && $0.repositorySelection == "selected"
        }) else { throw GitHubError.privileges }
        let active = installations.filter { $0.suspendedAt == nil }
        guard !active.isEmpty else { throw GitHubError.installation }
        return active
    }

    /// A user can change the CLI's active account between any two invocations.
    /// Recheck identity again before publishing a list or details to the UI.
    private func checkCLI(_ account: GitHubAccount, identity: Identity) async throws {
        if registration.usesCLI {
            guard try await verify(nil, expected: account) == identity else { throw GitHubError.signIn }
        }
    }

    private struct Metadata: Decodable {
        struct Branch: Decodable {
            struct Repository: Decodable {
                struct Permissions: Decodable { let push: Bool? }
                let fullName: String
                let permissions: Permissions?
                let allowMergeCommit, allowSquashMerge, allowRebaseMerge: Bool?
            }
            let sha, ref: String
            let repo: Repository?
        }
        let title, state, updatedAt: String
        let number: Int
        let draft, merged: Bool
        let mergeable: Bool?
        let mergeableState, createdAt: String?
        var methods: [String] {
            [("squash", base.repo?.allowSquashMerge), ("merge", base.repo?.allowMergeCommit),
             ("rebase", base.repo?.allowRebaseMerge)].compactMap { $0.1 == false ? nil : $0.0 }
        }
        let base, head: Branch
        let user: GitHubUser?
        let body: String?
        let additions, deletions, changedFiles, commits: Int?

        func summary(_ pull: GitHubPull) -> GitHubPullSummary {
            let status: GitHubPullState = merged ? .merged : state == "closed" ? .closed : .open
            return GitHubPullSummary(pull: pull, state: status, title: String(title.prefix(512)),
                                     author: user?.login ?? "Unknown", source: head.ref, destination: base.ref,
                                     updated: updatedAt, sha: head.sha, draft: draft && status == .open,
                                     additions: additions, deletions: deletions, changedFiles: changedFiles,
                                     commits: commits, observed: Date())
        }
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
    struct Review: Decodable {
        let user: GitHubUser?
        let state: String
        let commitId, body, submittedAt: String?
        let id: UInt64?
    }

    private func metadata(_ pull: GitHubPull, _ token: String?) async throws -> Metadata {
        let (pr, _): (Metadata, Bool) = try await get(.pull(pull), token: token)
        guard pr.number == pull.number, pr.base.repo?.fullName.lowercased() == pull.repo,
              ["open", "closed"].contains(pr.state),
              [pr.additions, pr.deletions, pr.changedFiles, pr.commits].allSatisfy({ ($0 ?? 0) >= 0 }),
              pr.head.sha.range(of: "^[a-f0-9]{40}$", options: .regularExpression) != nil else { throw GitHubError.invalid }
        return pr
    }

    func collect<Item>(_ label: String, warnings: inout [String], partial: Bool = false,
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
            } catch let failure as GitHubError where partial && [.invalid, .denied, .offline].contains(failure) {
                warnings.append("\(label) unavailable. \(failure.localizedDescription)")
                break
            }
        }
        return list
    }

    private func verifyRepository(_ pull: GitHubPull, account: GitHubAccount, identity: Identity, token: String?) async throws {
        let repository = GitHubRepository(pull: pull)
        let verified = try await verify(token, expected: account, repository: repository)
        guard verified == identity else { throw GitHubError.signIn }
    }

    /// Amortize the identity and installation checks over a small batch from
    /// exactly one approved repository. A missing PR must not hide its peers.
    func summaries(_ pulls: [GitHubPull], account: GitHubAccount, identity: Identity,
                   token: String?) async throws -> [GitHubPull: Result<GitHubPullSummary, GitHubError>] {
        guard let first = pulls.first, pulls.count <= Self.summaryLimit,
              pulls.allSatisfy({ $0.site == first.site && $0.repo == first.repo }) else {
            throw GitHubError.configuration
        }
        try await verifyRepository(first, account: account, identity: identity, token: token)
        var results: [GitHubPull: Result<GitHubPullSummary, GitHubError>] = [:]
        for pull in pulls {
            do {
                results[pull] = .success(try await metadata(pull, token).summary(pull))
            } catch let issue as GitHubError where [.missing, .denied, .invalid].contains(issue) {
                results[pull] = .failure(issue)
            }
        }
        try await checkCLI(account, identity: identity)
        return results
    }

    func validate(_ action: PullAction, key: GitHubSnapshot.Key, identity: Identity, destination: String) async throws {
        guard registration.usesCLI else { throw GitHubError.configuration }
        try await verifyRepository(key.pull, account: key.account, identity: identity, token: nil)
        let pr = try await metadata(key.pull, nil)
        guard !pr.merged, pr.state == "open", pr.head.sha == key.sha, pr.base.ref == destination else {
            throw GitHubError.moved
        }
        switch action {
        case .approve:
            guard pr.user?.id != identity.user.id else { throw GitHubError.denied }
        case .merge(let method):
            guard !pr.draft, pr.mergeable == true, pr.mergeableState == "clean",
                  pr.base.repo?.permissions?.push != false, pr.methods.contains(method) else { throw GitHubError.denied }
        case .update:
            guard pr.base.repo?.permissions?.push != false else { throw GitHubError.denied }
        }
        try await checkCLI(key.account, identity: identity)
    }

    static let summaryLimit = 8

    func read(_ pull: GitHubPull, account: GitHubAccount, identity: Identity, token: String?) async throws -> GitHubSnapshot {
        try await details(pull, account: account, identity: identity, token: token, viewer: false).snapshot
    }

    func details(_ pull: GitHubPull, account: GitHubAccount, identity: Identity,
                 token: String?, viewer: Bool = true) async throws -> GitHubPullDetails {
        try await verifyRepository(pull, account: account, identity: identity, token: token)
        let first = try await metadata(pull, token)
        let sha = first.head.sha
        var warnings: [String] = []
        if first.head.repo == nil { warnings.append("Source repository unavailable") }
        let checks: [String] = try await collect("Checks", warnings: &warnings, partial: viewer) { page in
            let (batch, more): (Checks, Bool) = try await get(.checks(pull, sha), token: token, page: page)
            guard batch.checkRuns.allSatisfy({ $0.headSha == sha }) else { throw GitHubError.moved }
            return (batch.checkRuns.map { "\($0.name) · \($0.conclusion ?? $0.status)" }, more)
        }
        let statuses: [String] = try await collect("Commit statuses", warnings: &warnings, partial: viewer) { page in
            let (batch, more): (Statuses, Bool) = try await get(.statuses(pull, sha), token: token, page: page)
            guard batch.sha == sha else { throw GitHubError.moved }
            return (batch.statuses.map { "\($0.context) · \($0.state)" }, more)
        }
        let submitted: [Review] = try await collect("Reviews", warnings: &warnings, partial: viewer) { page in
            let (batch, more): ([Review], Bool) = try await get(.reviews(pull), token: token, page: page)
            return (batch.filter { $0.state != "PENDING" }, more)
        }
        let reviews = submitted.map {
            GitHubSnapshot.Review(name: $0.user?.login ?? "Unknown", state: $0.state, commit: $0.commitId)
        }
        var comments = viewer ? try await discussion(pull, token: token, reviews: submitted, warnings: &warnings) : []
        let files = viewer ? try await changedFiles(pull, token: token, warnings: &warnings) : []
        if viewer {
            comments += try await activity(pull, token: token, warnings: &warnings)
            if let created = first.createdAt {
                comments.append(.init(id: "opened", author: first.user?.login ?? "Unknown", body: "",
                                      created: created, path: nil, line: nil, reviewState: nil, event: "opened"))
            }
            comments.sort { $0.created < $1.created }
        }
        let last = try await metadata(pull, token)
        guard last.head.sha == sha, !viewer || last.base.sha == first.base.sha else { throw GitHubError.moved }
        if viewer, let count = last.changedFiles, files.count < count {
            warnings.append("Showing \(files.count) of \(count) changed files.")
        }
        try await checkCLI(account, identity: identity)
        let summary = last.summary(pull)
        let body = Self.preview(last.body ?? "", bytes: 128 * 1024)
        if body.clipped { warnings.append("Description truncated") }
        let snapshot = summary.snapshot(account: account, checks: checks, statuses: statuses,
                                        reviews: reviews, warnings: warnings)
        return GitHubPullDetails(summary: summary, snapshot: snapshot, body: body.text, files: files, comments: comments,
                                 mergeable: last.mergeable, mergeState: last.mergeableState ?? "unknown",
                                 canPush: last.base.repo?.permissions?.push, methods: last.methods)
    }
}

extension GitHubAPI {
    private struct Repositories: Decodable {
        struct Repo: Decodable { let fullName: String }
        let repositories: [Repo]
    }

    /// Even a public repository must belong to this installation's selection.
    /// Never follow server-supplied pagination URLs or enumerate beyond the cap.
    private func verifySelection(_ id: UInt64, repository: GitHubRepository, token: String?) async throws {
        for page in 1...3 {
            let (batch, more): (Repositories, Bool) = try await get(.repositories(id), token: token, page: page)
            if batch.repositories.contains(where: { $0.fullName.lowercased() == repository.name }) { return }
            if !more { break }
        }
        throw GitHubError.installation
    }

    func access(_ account: GitHubAccount, identity: Identity, token: String?) async throws -> GitHubAccess {
        try setOwner(account)
        var result = GitHubAccess()
        var organizations: [String] = []
        var repositories: [Repositories.Repo] = []
        if registration.usesCLI {
            try await checkCLI(account, identity: identity)
        } else {
            let installations = try await approvedInstallations(token)
            guard installations.first?.appId == identity.appID else { throw GitHubError.signIn }
            organizations = installations.compactMap { entry in
                guard let owner = entry.account?.login else { return nil }
                if let type = entry.targetType { return type == "Organization" ? owner : nil }
                return owner.lowercased() == identity.user.login.lowercased() ? nil : owner
            }
            for (index, installation) in installations.enumerated() {
                guard let owner = installation.account?.login, let id = installation.id, id > 0 else { continue }
                if repositories.count >= 300 || index >= 30 {
                    result.warnings.append("More repositories may be available on GitHub.")
                    break
                }
                let selected: [Repositories.Repo] = try await collect(owner, warnings: &result.warnings) { page in
                    let (batch, more): (Repositories, Bool) = try await get(.repositories(id), token: token, page: page)
                    return (batch.repositories, more)
                }
                repositories += selected.filter { $0.fullName.lowercased().hasPrefix(owner.lowercased() + "/") }
            }
        }
        result.organizations = Set(organizations.filter {
            GitHubRepository.valid(owner: $0[...], name: "repo")
        }).sorted()
        result.repositories = Set(repositories.compactMap {
            GitHubRepository("\(registration.site.host)/\($0.fullName.lowercased())")
        }).sorted { $0.name < $1.name }
        return result
    }

    private struct OpenPull: Decodable {
        struct Base: Decodable { let repo: Repositories.Repo }
        let base: Base
        let state, title: String
        let number: Int
    }

    func openPulls(_ repository: GitHubRepository, account: GitHubAccount, identity: Identity,
                   token: String?) async throws -> GitHubOpenPulls {
        let verified = try await verify(token, expected: account, repository: repository)
        guard verified == identity else { throw GitHubError.signIn }
        let (batch, more): ([OpenPull], Bool) = try await get(.open(repository), token: token)
        guard batch.count <= 30, Set(batch.map(\.number)).count == batch.count else { throw GitHubError.invalid }
        let items = try batch.map { pr -> GitHubOpenPulls.Item in
            guard pr.base.repo.fullName.lowercased() == repository.name, pr.state == "open",
                  let pull = GitHubPull("\(repository.name)#\(pr.number)", site: repository.site) else {
                throw GitHubError.invalid
            }
            return .init(id: pull, title: String(pr.title.prefix(300)))
        }
        try await checkCLI(account, identity: identity)
        return GitHubOpenPulls(account: account, repository: repository, items: items, more: more, observed: Date())
    }
}
