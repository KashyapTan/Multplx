import Foundation

extension GitHubAPI {
    private struct File: Decodable {
        let filename, status: String
        let previousFilename, patch: String?
        let additions, deletions: Int
    }

    private struct Comment: Decodable {
        let id: UInt64
        let user: GitHubUser?
        let body, createdAt: String
        let path: String?
        let line: Int?
    }

    /// Bound aggregate memory separately from the HTTP transport's per-page
    /// limit. A missing patch (binary or omitted by GitHub) stays distinguishable
    /// from a patch clipped locally. Never use a response's raw or download URL.
    static func preview(_ value: String, bytes: Int) -> (text: String, clipped: Bool) {
        guard value.utf8.count > bytes else { return (value, false) }
        return (String(decoding: value.utf8.prefix(bytes), as: UTF8.self), true)
    }

    func changedFiles(_ pull: GitHubPull, token: String?, warnings: inout [String]) async throws -> [GitHubPullFile] {
        var budget = 2 * 1024 * 1024
        var paths = Set<String>()
        let result: [GitHubPullFile] = try await collect("Changed files", warnings: &warnings, partial: true) { page in
            let (batch, more): ([File], Bool) = try await get(.files(pull), token: token, page: page)
            guard batch.count <= 100, batch.allSatisfy({
                !$0.filename.isEmpty && $0.additions >= 0 && $0.deletions >= 0
            }) else { throw GitHubError.invalid }
            let rows: [GitHubPullFile] = batch.compactMap { file in
                guard paths.insert(file.filename).inserted else { return nil }
                let patch = file.patch.map { Self.preview($0, bytes: min(budget, 192 * 1024)) }
                budget = max(0, budget - (patch?.text.utf8.count ?? 0))
                return GitHubPullFile(path: file.filename, status: file.status, previous: file.previousFilename,
                                      patch: patch?.text, additions: file.additions, deletions: file.deletions,
                                      truncated: patch?.clipped ?? false)
            }
            return (rows, more)
        }
        if result.contains(where: \.truncated) { warnings.append("Some file patches are truncated.") }
        return result
    }

    func discussion(_ pull: GitHubPull, token: String?, reviews: [Review],
                    warnings: inout [String]) async throws -> [GitHubPullComment] {
        var items = reviews.compactMap { review -> GitHubPullComment? in
            guard let id = review.id else { return nil }
            let body = review.body ?? ""
            return GitHubPullComment(id: "review-\(id)", author: review.user?.login ?? "Unknown", body: body,
                                     created: review.submittedAt ?? "", path: nil, line: nil, reviewState: review.state)
        }
        for inline in [false, true] {
            let label = inline ? "Inline comments" : "Conversation"
            let endpoint: Resource = inline ? .inline(pull) : .conversation(pull)
            let comments: [Comment] = try await collect(label, warnings: &warnings, partial: true) { page in
                let (batch, more): ([Comment], Bool) = try await get(endpoint, token: token, page: page)
                guard batch.count <= 100 else { throw GitHubError.invalid }
                return (batch, more)
            }
            items += comments.map { comment in
                GitHubPullComment(id: "\(inline ? "inline" : "comment")-\(comment.id)",
                                  author: comment.user?.login ?? "Unknown", body: comment.body, created: comment.createdAt,
                                  path: inline ? comment.path : nil, line: inline ? comment.line : nil, reviewState: nil)
            }
        }
        // Prefer keeping the latest remarks when long threads exceed the preview budget.
        var seen = Set<String>()
        var budget = 512 * 1024
        var partial = false
        var result: [GitHubPullComment] = []
        for item in items.sorted(by: { $0.created > $1.created }) where seen.insert(item.id).inserted {
            guard budget > 0 else { partial = true; break }
            let body = Self.preview(item.body, bytes: min(budget, 32 * 1024))
            budget -= body.text.utf8.count
            partial = partial || body.clipped
            result.append(GitHubPullComment(id: item.id, author: item.author, body: body.text + (body.clipped ? "…" : ""),
                                            created: item.created, path: item.path, line: item.line, reviewState: item.reviewState))
        }
        if partial { warnings.append("Discussion truncated") }
        return result.reversed()
    }
}
