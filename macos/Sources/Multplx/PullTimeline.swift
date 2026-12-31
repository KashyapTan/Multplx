import SwiftUI

extension GitHubAPI {
    // The timeline API includes heterogeneous events. Read only the fields
    // needed for display. Never follow URLs supplied in an event.
    struct Activity: Decodable {
        struct Person: Decodable { let name, login, date, slug, title: String? }
        let event, nodeId, createdAt, message, sha, commitId, ref: String?
        let actor, author, committer, requestedReviewer, requestedTeam, label, assignee, milestone: Person?

        func row(_ index: Int) -> GitHubPullComment? {
            // The dedicated comment and review routes include line anchors
            // and full bodies. Avoid showing them twice.
            guard let event, !["commented", "reviewed", "line-commented"].contains(event) else { return nil }
            let name = actor?.login ?? author?.login ?? author?.name ?? committer?.name ?? "GitHub"
            let subject: String?
            switch event {
            case "committed": subject = message?.split(whereSeparator: \.isNewline).first.map(String.init)
            case "commit-commented": subject = nil
            case "labeled", "unlabeled": subject = label?.name
            case "assigned", "unassigned": subject = assignee?.login
            case "review_requested", "review_request_removed": subject = requestedReviewer?.login ?? requestedTeam?.slug
            case "milestoned", "demilestoned": subject = milestone?.title
            default: subject = ref
            }
            let id = nodeId ?? sha ?? "\(index)"
            let hash = event == "committed" || event == "commit-commented" ? sha ?? commitId : nil
            return .init(id: "activity-\(event)-\(id)", author: String(name.prefix(100)),
                         body: "", created: createdAt ?? committer?.date ?? author?.date ?? "",
                         path: nil, line: nil, reviewState: nil, event: event, detail: subject.map { String($0.prefix(256)) },
                         commitSHA: hash.flatMap { value in
                             (7...64).contains(value.count) && value.allSatisfy { $0.isASCII && $0.isHexDigit } ? value : nil
                         })
        }
    }

    func activity(_ pull: GitHubPull, token: String?, warnings: inout [String]) async throws -> [GitHubPullComment] {
        let events: [Activity] = try await collect("Timeline", warnings: &warnings, partial: true) { page in
            let (batch, more): ([Activity], Bool) = try await get(.timeline(pull), token: token, page: page)
            guard batch.count <= 100 else { throw GitHubError.invalid }
            return (batch, more)
        }
        var seen = Set<String>()
        return events.enumerated().compactMap { index, event in
            guard let item = event.row(index), seen.insert(item.id).inserted else { return nil }
            return item
        }
    }
}

struct PullTimelineRow<Content: View>: View {
    let item: GitHubPullComment
    let date: String
    let first, last: Bool
    var pasteboard: NSPasteboard = .general
    @ViewBuilder let content: () -> Content
    @State private var hovered = false
    @FocusState private var focused: Bool
    @Environment(\.accessibilityEnabled) private var accessible
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var revealsMetadata: Bool { hovered || (focused && AstraInputMode.shared.keyboard) }

    private func commitLink(_ sha: String) -> some View {
        Button {
            pasteboard.clearContents()
            pasteboard.setString(sha, forType: .string)
        } label: {
            Text(verbatim: String(sha.prefix(7))).font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary).padding(.vertical, 3).contentShape(Rectangle())
        }
        .astraButtonStyle(.plain).focused($focused)
        .help("Copy " + sha).accessibilityLabel("Copy commit " + String(sha.prefix(7)))
        .opacity(revealsMetadata ? 1 : 0.001)
        .allowsHitTesting(revealsMetadata || accessible)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: revealsMetadata)
    }

    private var appearance: (symbol: String, title: String, color: Color) {
        let muted = AstraStyle.muted
        switch item.event ?? item.reviewState?.lowercased() ?? "commented" {
        case "commit-commented": return ("text.bubble", "commented on commit", muted)
        case "base_ref_changed", "base_ref_force_pushed": return ("arrow.triangle.branch", "changed the base branch", muted)
        case "connected", "linked": return ("link", "linked an issue", muted)
        case "disconnected", "unlinked": return ("link", "unlinked an issue", muted)
        case "added_to_project", "added_to_project_v2": return ("rectangle.stack", "added to a project", muted)
        case "removed_from_project", "removed_from_project_v2": return ("rectangle.stack.badge.minus", "removed from a project", muted)
        case "moved_columns_in_project": return ("arrow.right.square", "moved to another column", muted)
        case "auto_merge_enabled": return ("arrow.triangle.merge", "enabled auto-merge", .green)
        case "auto_merge_disabled": return ("arrow.triangle.merge", "disabled auto-merge", muted)
        case "pinned": return ("pin", "pinned the conversation", muted)
        case "unpinned": return ("pin.slash", "unpinned the conversation", muted)
        case "subscribed": return ("bell", "subscribed", muted)
        case "unsubscribed": return ("bell.slash", "unsubscribed", muted)
        case "mentioned": return ("at", "was mentioned", muted)
        case "comment_deleted": return ("trash", "deleted a comment", muted)
        case "deployed": return ("shippingbox", "deployed changes", muted)
        case "opened": return ("arrow.triangle.branch", "opened this pull request", .green)
        case "committed": return ("point.topleft.down.to.point.bottomright.curvepath", "committed", muted)
        case "review_requested": return ("eye", "requested a review from", muted)
        case "review_request_removed": return ("eye.slash", "removed the review request for", muted)
        case "review_dismissed", "dismissed": return ("minus.circle", "dismissed a review", muted)
        case "approved": return ("checkmark.circle.fill", "approved", .green)
        case "changes_requested": return ("exclamationmark.circle", "requested changes", .orange)
        case "commented": return ("text.bubble", item.path == nil ? "commented" : "commented on a file", muted)
        case "merged": return ("arrow.triangle.merge", "merged this pull request", .purple)
        case "closed": return ("xmark.circle", "closed this pull request", .red)
        case "reopened": return ("arrow.counterclockwise", "reopened this pull request", .green)
        case "labeled": return ("tag", "added a label", muted)
        case "unlabeled": return ("tag.slash", "removed a label", muted)
        case "assigned": return ("person.badge.plus", "assigned", muted)
        case "unassigned": return ("person.badge.minus", "unassigned", muted)
        case "milestoned": return ("flag", "added to milestone", muted)
        case "demilestoned": return ("flag.slash", "removed from milestone", muted)
        case "renamed": return ("pencil", "edited the title", muted)
        case "ready_for_review": return ("eye", "marked ready for review", .green)
        case "convert_to_draft": return ("doc", "converted to draft", muted)
        case "head_ref_deleted": return ("trash", "deleted the branch", muted)
        case "head_ref_restored": return ("arrow.uturn.backward", "restored the branch", muted)
        case "head_ref_force_pushed": return ("arrow.up.circle", "force-pushed", muted)
        case "cross-referenced", "referenced": return ("link", "linked a reference", muted)
        case "locked": return ("lock", "locked the conversation", muted)
        case "unlocked": return ("lock.open", "unlocked the conversation", muted)
        default: return ("circle.dotted", (item.event ?? "reviewed").replacingOccurrences(of: "_", with: " "), muted)
        }
    }

    var body: some View {
        let event = appearance
        let commit = item.event == "committed"
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(verbatim: item.author).fontWeight(.semibold).lineLimit(1)
                Text(verbatim: event.title).foregroundStyle(.secondary).accessibilityValue(Text(verbatim: date))
                if let subject = item.detail, !commit {
                    Text(verbatim: subject).lineLimit(1).truncationMode(.middle)
                        .padding(.horizontal, 7).padding(.vertical, 2).background(AstraStyle.hover, in: Capsule())
                        .help(subject)
                }
                Spacer(minLength: 0)
                if !commit, let sha = item.commitSHA { commitLink(sha) }
                Text(verbatim: date).font(.astra(.caption)).foregroundStyle(.secondary).lineLimit(1)
                    .accessibilityHidden(true).opacity(revealsMetadata ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: revealsMetadata)
            }.font(.astra(.callout)).frame(minHeight: 26)
            if commit {
                HStack {
                    Text(verbatim: item.detail ?? "").lineLimit(2).textSelection(.enabled)
                    Spacer()
                    if let sha = item.commitSHA { commitLink(sha) }
                }.font(.astra(.callout))
            } else if !item.body.isEmpty || item.path != nil {
                content()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 40).padding(.bottom, last ? 0 : 17)
        .background(alignment: .topLeading) {
            ZStack(alignment: .top) {
                Rectangle().fill(AstraStyle.line).frame(width: 2)
                    .padding(.top, first ? 13 : 0).opacity(last ? 0 : 1)
                if last && !first { Rectangle().fill(AstraStyle.line).frame(width: 2, height: 13) }
                Image(systemName: event.symbol).font(.system(size: 13, weight: .medium))
                    .foregroundStyle(event.color).frame(width: 26, height: 26)
                    .background(AstraStyle.hover, in: Circle()).background(AstraStyle.base, in: Circle())
            }.frame(width: 26)
        }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }
}
