import Foundation

extension GitHubRepository {
    // A pull already has a validated and canonical site and repository.
    init(pull: GitHubPull) {
        site = pull.site
        name = pull.repo
    }
}

enum GitHubPullState: String, CaseIterable, Hashable, Sendable {
    case open = "Open", merged = "Merged", closed = "Closed"
}

/// The widget only needs the pull endpoint. Draft is an attribute of an open
/// pull, and a merged pull has state "closed" in GitHub's REST response.
struct GitHubPullSummary: Equatable, Sendable {
    let pull: GitHubPull
    let state: GitHubPullState
    let title, author, source, destination, updated, sha: String
    let draft: Bool
    let additions, deletions, changedFiles, commits: Int?
    let observed: Date

    var stateLabel: String { draft ? "Draft" : state.rawValue }

    func matches(_ snapshot: GitHubSnapshot) -> Bool {
        pull == snapshot.key.pull && sha == snapshot.key.sha && updated == snapshot.updated
            && title == snapshot.title && stateLabel == snapshot.state
            && source == snapshot.source && destination == snapshot.destination
    }

    func matches(_ details: GitHubPullDetails) -> Bool {
        // Distinct returned files set a lower bound even when the old total was omitted.
        // A partial preview can legitimately contain fewer rows than the new total.
        if let changedFiles, changedFiles < details.files.count { return false }
        func compatible(_ latest: Int?, _ cached: Int?) -> Bool {
            latest == nil || cached == nil || latest == cached
        }
        let previous = details.summary
        return matches(details.snapshot) && compatible(changedFiles, previous.changedFiles)
            && compatible(additions, previous.additions) && compatible(deletions, previous.deletions)
            && compatible(commits, previous.commits)
    }

    func snapshot(account: GitHubAccount, checks: [String], statuses: [String], reviews: [GitHubSnapshot.Review],
                  warnings: [String], checked: Date? = nil) -> GitHubSnapshot {
        GitHubSnapshot(key: .init(account: account, pull: pull, sha: sha), title: title,
                       state: stateLabel, source: source, destination: destination, updated: updated,
                       checks: checks, statuses: statuses, reviews: reviews, warnings: warnings,
                       observed: checked ?? observed)
    }
}

struct GitHubPullDetails: Equatable, Sendable {
    let summary: GitHubPullSummary
    let snapshot: GitHubSnapshot
    let body: String
    let files: [GitHubPullFile]
    let comments: [GitHubPullComment]
    var mergeable: Bool?
    var mergeState = "unknown"
    var canPush: Bool?
    var methods = ["squash", "merge", "rebase"]
}

/// Paths and patches are display text only. No local file access or patch
/// application is supported, including for paths in review comments.
struct GitHubPullFile: Identifiable, Equatable, Sendable {
    var id: String { path }
    let path, status: String
    let previous, patch: String?
    let additions, deletions: Int
    let truncated: Bool
}

struct GitHubPullComment: Identifiable, Equatable, Sendable {
    let id, author, body, created: String
    let path: String?
    let line: Int?
    let reviewState: String?
    var event: String?
    var detail: String?
    var commitSHA: String?
}
