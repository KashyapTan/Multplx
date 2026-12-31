import SwiftUI

enum PullRequestTab: String, CaseIterable {
    case summary = "Summary", timeline = "Timeline", files = "Files"

    var icon: String {
        switch self {
        case .summary: "details"
        case .timeline: "messages-square"
        case .files: "files"
        }
    }
}

/// Pull actions are bound to the current authenticated inspector and revision.
struct GitPullRequestViewer: View {
    let row: GitPullRequestRow
    let details: GitHubPullDetails?
    let canRead: Bool
    let settings: () -> Void
    let refresh: () -> Void
    let openExternal: () -> Void
    let close: () -> Void
    var login: String?
    var perform: ((PullAction) async throws -> Void)?
    @State var tab = PullRequestTab.summary
    @State var file: String?
    @State private var search = ""
    @State private var timelineLimit = 40

    private var pull: GitHubPull { row.id }
    private var selected: GitHubPullFile? { details?.files.first { $0.path == file } }

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= 760
            content(wide: wide)
                .padding(.horizontal, wide ? 14 : 0)
                .padding(.vertical, wide ? 6 : 0)
        }
        .font(.astra(.body))
        .foregroundStyle(AstraStyle.text, AstraStyle.muted)
        // A metadata refresh can temporarily discard the heavyweight details
        // while a reader is viewing a patch on the same commit.
        .onChange(of: row.summary?.sha) { _, _ in file = nil; search = ""; timelineLimit = 40 }
    }

    private func content(wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: wide ? 16 : 12) {
            toolbar
            if let summary = row.summary {
                title(summary, wide: wide)
            }
            if let issue = row.issue {
                Text(verbatim: issue).foregroundStyle(.secondary).font(.astra(.callout))
                    .textSelection(.enabled)
            }
            if !canRead {
                Button("GitHub settings…", action: settings).astraButtonStyle(.link)
                    .accessibilityIdentifier("pr-viewer-settings")
            } else if let details {
                tabs.frame(maxWidth: 364).padding(.bottom, 6)
                if tab == .files {
                    files(details, wide: wide)
                } else {
                    article(details, wide: wide)
                }
            } else if row.loading {
                ProgressView().controlSize(.small).accessibilityLabel("Loading pull request details")
                    .frame(maxWidth: .infinity).padding(.top, 12)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var toolbar: some View {
        HStack(spacing: 4) {
            AstraIcon(row.summary?.statusIcon ?? "circle-help", size: 16)
            Text(verbatim: pull.displayName)
                .font(.astra(.callout, weight: .medium)).lineLimit(1).truncationMode(.middle)
                .help(pull.label).textSelection(.enabled)
            Spacer(minLength: 0)
            if canRead {
                PullRequestButton(title: "Refresh pull request", identifier: "pr-viewer-refresh",
                                  help: row.summary.map { "Refresh pull request · Checked \($0.observed.formatted())" },
                                  action: refresh) {
                    ZStack {
                        AstraIcon("refresh").opacity(row.loading ? 0 : 1)
                        AstraRefreshIndicator(refreshing: row.loading, label: "Refreshing pull request")
                    }.frame(width: 28, height: 28)
                }
                .disabled(row.loading)
            }
            AstraIconButton("Open \(pull.label) on GitHub", icon: "open-external", action: openExternal)
                .accessibilityIdentifier("pr-viewer-external")
            AstraIconButton("Close viewer", icon: "x", action: close)
                .accessibilityIdentifier("pr-viewer-close")
        }
    }

    private func title(_ summary: GitHubPullSummary, wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: summary.title).font(.astra(size: wide ? 21 : 17, weight: .semibold))
                .textSelection(.enabled).lineLimit(3).help(summary.title)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 6) {
                Text(verbatim: row.status).font(.astra(size: 12, weight: .semibold))
                    .foregroundStyle(summary.state == .open ? Color.green : AstraStyle.text)
                    .padding(.horizontal, 9).padding(.vertical, 3)
                    .background((summary.state == .open ? Color.green : AstraStyle.muted).opacity(0.12), in: Capsule())
                if !summary.author.isEmpty {
                    Text(verbatim: "@\(summary.author)").lineLimit(1).foregroundStyle(.secondary)
                }
                if wide {
                    Text("·").foregroundStyle(.secondary)
                    branches(summary)
                }
                Spacer(minLength: 0)
                if let plus = summary.additions, let minus = summary.deletions {
                    GitDelta(plus: plus, minus: minus).fixedSize()
                }
            }
            .font(.astra(.callout))
            if !wide { branches(summary) }
        }
        .help("Checked \(summary.observed.formatted())")
    }

    private func branches(_ summary: GitHubPullSummary) -> some View {
        HStack(spacing: 6) {
            AstraIcon("git-branch", size: 13)
            Text(verbatim: summary.source).truncationMode(.middle).help(summary.source)
            AstraIcon("arrow-right", size: 12)
            Text(verbatim: summary.destination).truncationMode(.middle).help(summary.destination)
        }
        .lineLimit(1).textSelection(.enabled)
        .font(.astra(.subheadline)).foregroundStyle(.secondary)
    }

    private var tabs: some View {
        HStack(spacing: 2) {
            ForEach(PullRequestTab.allCases, id: \.self) { item in
                PullRequestButton(title: item.rawValue, identifier: "pr-viewer-" + item.rawValue.lowercased(),
                                  selected: tab == item, action: {
                    tab = item
                    file = nil
                }) {
                    HStack(spacing: 5) {
                        AstraIcon(item.icon, size: 14)
                        Text(item.rawValue).lineLimit(1)
                        if item == .files, let count = row.summary?.changedFiles {
                            Text(verbatim: String(count)).font(.astra(.caption)).foregroundStyle(.secondary)
                        }
                    }
                    .font(.astra(.callout, weight: .medium))
                    .frame(maxWidth: .infinity, minHeight: 28)
                    .foregroundStyle(item == tab ? AstraStyle.text : AstraStyle.muted)
                }
            }
        }
    }

    private func warnings(_ messages: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(AstraStringItem.rows(messages)) { warning in
                HStack(alignment: .top, spacing: 6) {
                    AstraIcon("triangle-alert", size: 13)
                    Text(verbatim: warning.text).textSelection(.enabled)
                }
            }
        }.font(.astra(.subheadline)).foregroundStyle(.secondary)
    }

    private func article(_ details: GitHubPullDetails, wide: Bool) -> some View {
        HStack(alignment: .top, spacing: 36) {
            AstraScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !wide { status(details) }
                    if !details.snapshot.warnings.isEmpty { warnings(details.snapshot.warnings) }
                    if tab == .summary {
                        if details.body.isEmpty {
                            Text("No description provided.").foregroundStyle(.secondary)
                        } else {
                            PullRequestMarkdown(text: details.body, size: wide ? 15 : 13).equatable()
                        }

                    } else {
                        timeline(details)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(tab)
            if wide {
                AstraScrollView {
                    VStack(alignment: .leading, spacing: 18) { status(details) }
                        .padding(16)
                        .background(AstraStyle.hover.opacity(0.65), in: RoundedRectangle(cornerRadius: 13))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 302)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .top)
    }

    @ViewBuilder private func status(_ details: GitHubPullDetails) -> some View {
        let summary = details.summary
        PullReviewPanel(details: details, login: login, perform: perform)
            .id(details.snapshot.key)
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(verbatim: String(summary.sha.prefix(10))).font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled).help(summary.sha)
                AstraIconButton("Copy head commit ID", icon: "copy", size: 12) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(summary.sha, forType: .string)
                }
                Spacer(minLength: 0)
                if let count = summary.commits { Text(count == 1 ? "1 commit" : "\(count) commits") }
            }
            if !summary.updated.isEmpty { Text(verbatim: "Updated " + date(summary.updated)) }
            if row.stale { Text("Checked \(summary.observed.formatted())") }
        }.font(.astra(.subheadline)).foregroundStyle(.secondary)
    }

    @ViewBuilder private func timeline(_ details: GitHubPullDetails) -> some View {
        if details.comments.isEmpty {
            Text("No activity to show.").foregroundStyle(.secondary)
        } else {
            // LazyVStack re-estimates the height of offscreen Markdown on each
            // scroll. A changing visible range can invalidate its own layout
            // indefinitely. Mount a bounded initial batch with exact geometry.
            VStack(alignment: .leading, spacing: 0) {
                ForEach(details.comments.prefix(timelineLimit)) { comment in
                    PullTimelineRow(item: comment, date: date(comment.created),
                                    first: comment.id == details.comments.first?.id,
                                    last: comment.id == details.comments.last?.id) {
                        if let path = comment.path {
                            let location = path + (comment.line.map { " · line \($0)" } ?? "")
                            if details.files.contains(where: { $0.path == path }) {
                                PullRequestButton(title: "View " + location, identifier: "pr-viewer-location-" + comment.id,
                                                  action: { search = ""; file = path; tab = .files }) {
                                    HStack(spacing: 5) {
                                        AstraIcon("file-code", size: 14)
                                        Text(verbatim: location).lineLimit(1).truncationMode(.middle)
                                    }.font(.astra(.callout, weight: .medium)).frame(minHeight: 22)
                                }
                            } else {
                                Text(verbatim: location).font(.astra(.callout)).foregroundStyle(.secondary)
                            }
                        }
                        if !comment.body.isEmpty {
                            PullRequestMarkdown(text: comment.body, size: 14).equatable()
                        }
                    }
                }
                if details.comments.count > timelineLimit {
                    Button("Show more activity") { timelineLimit += 40 }
                        .astraButtonStyle(.link)
                        .accessibilityIdentifier("pr-viewer-more-activity")
                }
            }
        }
    }

    private func date(_ raw: String) -> String {
        guard let parsed = try? Date(raw, strategy: .iso8601) else { return raw }
        return parsed.formatted(date: .abbreviated, time: .shortened)
    }
}

extension GitPullRequestViewer {
    private func files(_ details: GitHubPullDetails, wide: Bool) -> some View {
        let matches = details.files.filter {
            search.isEmpty || $0.path.localizedCaseInsensitiveContains(search)
                || $0.previous?.localizedCaseInsensitiveContains(search) == true
        }
        let current = wide ? matches.first { $0.path == file } ?? matches.first : selected
        return HStack(alignment: .top, spacing: 16) {
            if wide || current == nil {
                VStack(alignment: .leading, spacing: 8) {
                    if details.files.count > 6 || !search.isEmpty {
                        HStack(spacing: 6) {
                            AstraIcon("search", size: 13)
                            TextField("Find a file", text: $search).textFieldStyle(.plain).astraKeyboardFocus()
                                .accessibilityIdentifier("pr-viewer-search")
                        }
                        .padding(7).background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 7))
                    }
                    AstraScrollView {
                        if !wide { status(details) }
                        if !details.snapshot.warnings.isEmpty { warnings(details.snapshot.warnings) }
                        if matches.isEmpty {
                            Text(details.files.isEmpty ? "No files to show." : "No matching files.")
                                .foregroundStyle(.secondary)
                        } else {
                            fileList(matches, selected: current?.id)
                        }
                    }
                }
                .padding(wide ? 10 : 0)
                .background(wide ? AstraStyle.hover.opacity(0.65) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
                .frame(maxWidth: wide ? 304 : .infinity, alignment: .topLeading)
            }
            if let current {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 4) {
                        if !wide {
                            AstraIconButton("Show all files", icon: "chevron-left", size: 15) { file = nil }
                                .accessibilityIdentifier("pr-viewer-back")
                        }
                        fileLabel(current)
                    }
                    AstraScrollView {
                        if !wide, !details.snapshot.warnings.isEmpty { warnings(details.snapshot.warnings) }
                        if let patch = current.patch, !patch.isEmpty {
                            GitPatchPreview(text: patch, truncated: current.truncated, remote: true)
                                .accessibilityElement(children: .contain)
                                .accessibilityIdentifier("pr-viewer-patch")
                        } else {
                            Text("No patch available. Open on GitHub for the full change.").foregroundStyle(.secondary)
                        }
                    }
                    .id(current.id)
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
    }

    private func fileList(_ entries: [GitHubPullFile], selected: String?) -> some View {
        LazyVStack(alignment: .leading, spacing: 2) {
            ForEach(entries) { entry in
                PullRequestButton(title: "View changes to " + entry.path, identifier: "pr-viewer-file-" + entry.path,
                                  selected: entry.id == selected,
                                  value: "\(entry.status), \(entry.additions) additions, \(entry.deletions) deletions",
                                  action: { file = entry.path }) {
                    HStack(spacing: 8) {
                        AstraIcon("file-code", size: 15)
                        fileLabel(entry, compact: true)
                    }
                    .padding(7).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func fileLabel(_ entry: GitHubPullFile, compact: Bool = false) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 3) {
                let parts = entry.path.split(separator: "/")
                Text(verbatim: compact ? String(parts.last ?? Substring(entry.path)) : entry.path).font(.astra(.callout, weight: .medium))
                    .lineLimit(2).truncationMode(.middle).help(entry.path)
                let note = entry.previous.map { "From " + $0 } ?? entry.status.capitalized
                let folder = parts.dropLast().joined(separator: "/")
                Text(verbatim: compact && !folder.isEmpty && entry.status == "modified" ? folder : note).font(.astra(.subheadline)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(note)
            }.multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            GitDelta(plus: entry.additions, minus: entry.deletions)
                .font(.astra(.subheadline, weight: .medium)).fixedSize()
        }
    }
}
