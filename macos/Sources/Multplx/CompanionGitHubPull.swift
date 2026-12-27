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
}

struct GitHubPullDetails: Equatable, Sendable {
    let summary: GitHubPullSummary
    let snapshot: GitHubSnapshot
    let body: String
    let files: [GitHubPullFile]
    let comments: [GitHubPullComment]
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
}
