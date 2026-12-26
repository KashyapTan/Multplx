import Foundation

struct GitWidgetScope: Hashable, Sendable {
    let target: NativeTarget
    let projectID: String

    var managed: Bool { target.taskID != "main" }
    var initial: GitComparison { managed ? .combined : .working }

    @MainActor static func requested(host: NativeHostStore, agent: NativeAgent?, collapsed: Bool,
                                     stale: Bool, demo: Bool) -> Self? {
        guard !collapsed, !stale, !demo, let agent, let projectID = agent.projectID else { return nil }
        let candidate = Self(target: agent.target, projectID: projectID)
        return candidate.current(host) ? candidate : nil
    }

    @MainActor func current(_ host: NativeHostStore) -> Bool {
        host.hasLiveSnapshot && host.snapshot?.ownerID == target.ownerID
            && host.snapshot?.agents.contains { !$0.archived && $0.target == target && $0.projectID == projectID } == true
    }

    private struct Query: Encodable, Sendable {
        let target: NativeTarget
        let project_id: String
        let comparison: GitComparison
        let file: String?
    }

    private struct Response: Decodable, Sendable {
        let changes: GitChanges
    }

    @MainActor func read(_ host: NativeHostStore, comparison: GitComparison, file: String? = nil) async throws -> GitObservation {
        guard current(host), await host.readySnapshot(for: target) != nil, current(host) else { throw NativeHostError.stale }
        let query = Query(target: target, project_id: projectID, comparison: comparison, file: file)
        let response: Response = try await host.request("read_changes", query)
        try Task.checkCancellation()
        guard await host.readySnapshot(for: target) != nil, current(host) else { throw NativeHostError.stale }
        let result = response.changes
        guard result.project_id == projectID, result.comparison == comparison, managed == (result.base != nil),
              !result.head.isEmpty, result.tracked >= result.files.count, result.untracked >= result.names.count,
              Set(result.files.map(\.id)).count == result.files.count,
              (result.patch == nil) == (file == nil),
              file == nil || result.files.contains(where: { $0.id == file }) else { throw NativeHostError.invalidFrame }
        return GitObservation(scope: self, data: result, observed: Date())
    }
}

enum GitComparison: String, Codable, Sendable {
    case status, working, commits, combined

    var title: String {
        switch self {
        case .working: "HEAD → working tree"
        case .commits: "Base → HEAD"
        case .combined: "Base → working tree"
        case .status: "Working tree"
        }
    }
}

struct GitObservation {
    let scope: GitWidgetScope
    let data: GitChanges
    let observed: Date
}

struct GitChanges: Decodable, Sendable {
    struct File: Decodable, Sendable, Identifiable {
        let id, path: String
        let previous: String?
        let additions, deletions: Int?
    }

    let project_id, branch, head: String
    let comparison: GitComparison
    let base, origin: String?
    let staged, unstaged, conflicts, untracked: Int
    let names: [String]
    let tracked, binary, additions, deletions: Int
    let files: [File]
    let patch: String?
    let truncated: Bool

    var branchLabel: String { branch.isEmpty ? "Detached HEAD" : branch }
    var fileCount: String { tracked == 1 ? "1 file" : "\(tracked) files" }
    var isClean: Bool { staged == 0 && unstaged == 0 && conflicts == 0 && untracked == 0 }

    var actionTitle: String {
        if comparison == .status { return "View changes" }
        if tracked == 0 { return "No tracked changes" }
        return comparison == .combined ? "\(fileCount) since base" : "\(fileCount) changed"
    }

    var status: String {
        let entries = [(staged, "staged"), (unstaged, "unstaged"), (conflicts, "conflicted"), (untracked, "untracked")]
        let labels = entries.compactMap { count, label in count > 0 ? "\(count) \(label)" : nil }
        return labels.isEmpty ? "Clean" : labels.joined(separator: ", ")
    }
}

/// A link in a conversation is never promoted to a branch association.
/// Historical turns have no assignment ID on individual message records.
enum GitWidgetMentions {
    static func outsideList(_ links: [GitHubPull], list: GitHubOpenPulls?) -> [GitHubPull] {
        let shown = Set(list?.items.map(\.id) ?? [])
        return links.filter { !shown.contains($0) }
    }

    static func links(agent: NativeAgent, evidence: [NativeEvidence], site: GitHubSite?) -> [GitHubPull] {
        let messages = agent.messages.suffix(80).reversed().map(\.text)
        let summaries = evidence.lazy.filter {
            $0.verified && $0.target?.belongsToAssignment(agent.target) == true
        }.prefix(40).map(\.summary)
        var seen = Set<GitHubPull>()
        var rows: [GitHubPull] = []
        for text in messages + Array(summaries) {
            for link in GitHubPull.links(in: text, site: site) where seen.insert(link).inserted {
                rows.append(link)
                if rows.count == 30 { return rows }
            }
        }
        return rows
    }
}
