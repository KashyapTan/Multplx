import SwiftUI

extension GitHubPullState {
    var octicon: String {
        switch self {
        case .open: "octicons/git-pull-request-16"
        case .merged: "octicons/git-merge-16"
        case .closed: "octicons/git-pull-request-closed-16"
        }
    }
}

extension GitHubPullSummary {
    var isDraft: Bool { state == .open && draft }
    var statusIcon: String { isDraft ? "octicons/git-pull-request-draft-16" : state.octicon }
    var statusLabel: String { isDraft ? "Draft" : state.rawValue }
}

extension GitHubPull {
    var displayName: String { site.kind == .cloud ? "\(repo)#\(number)" : label }
}

/// Keep mentions whose state is unavailable reachable, without counting them as open.
struct GitPullRequestRow: Identifiable {
    let id: GitHubPull
    let agent: String?
    let summary: GitHubPullSummary?
    let stale: Bool
    let issue: String?
    let loading: Bool

    var status: String {
        if let summary { return (stale ? "Stale · " : "") + summary.statusLabel }
        return loading ? "Checking status" : "Status unavailable"
    }

    var help: String {
        [id.label, summary?.title, status, agent, issue, summary.map { "Checked \($0.observed.formatted())" }]
            .compactMap { $0 }.joined(separator: "\n")
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || [id.label, summary?.title, summary?.author, summary?.source, agent]
            .compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

/// All controls retain a full VoiceOver name, keyboard activation and a tooltip
/// even when the available width only fits the glyph.
struct PullRequestButton<Content: View>: View {
    let title: String
    let identifier: String
    var selected = false
    var value = ""
    var help: String?
    let action: () -> Void
    @ViewBuilder let content: () -> Content
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            content().contentShape(Rectangle())
        }
        .astraButtonStyle(.plain)
        .astraSelection(selected)
        .focusable(enabled).astraKeyboardFocus()
        .onKeyPress(keys: [.space, .return], phases: .down) { key in
            guard enabled, key.modifiers.isEmpty else { return .ignored }
            action()
            return .handled
        }
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(verbatim: value))
        .accessibilityIdentifier(identifier)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(Text(verbatim: help ?? title))
    }
}

struct GitPullRequestList: View {
    let rows: [GitPullRequestRow]
    let partial: Bool
    let size: CGSize
    let canRefresh: Bool
    let showGit: () -> Void
    let settings: () -> Void
    let refresh: () -> Void
    let open: (GitHubPull) -> Void
    var surface: GitWidgetSurface = .home
    @State private var choice: GitHubPullState?
    // Home starts on Open. Chat starts with the full session.
    private var filter: GitHubPullState? { surface == .home ? choice ?? .open : choice }
    @State private var query = ""
    @State private var searching = false
    @FocusState private var typing: Bool

    private var tiny: Bool { size.width < 116 }
    private var compact: Bool { size.width < 190 || size.height < 92 }
    private var canSearch: Bool { size.width >= 205 && size.height >= 110 && (rows.count > 6 || searching) }
    private var searchTerm: String { canSearch && searching ? query.trimmingCharacters(in: .whitespaces) : "" }

    var body: some View {
        let filtered = rows.filter { $0.matches(searchTerm) }
        let counts = filtered.reduce(into: [GitHubPullState: Int]()) { counts, row in
            if let state = row.summary?.state { counts[state, default: 0] += 1 }
        }
        let verified = filtered.filter { filter == nil || $0.summary?.state == filter }
        let pending = filter == .open ? filtered.filter { $0.summary == nil } : []
        VStack(alignment: .leading, spacing: compact ? 2 : 5) {
            HStack(spacing: 2) {
                if surface == .thread {
                    threadMenu(total: filtered.count, counts: counts)
                } else {
                    ForEach(GitHubPullState.allCases, id: \.self) { state in
                        filterButton(state, count: counts[state, default: 0])
                    }
                }
                Spacer(minLength: 0)
                if canSearch {
                    AstraIconButton("Find pull requests", icon: "search", size: 14, selected: searching) {
                        searching.toggle()
                        typing = searching
                        if !searching { query = "" }
                    }
                    .accessibilityIdentifier("widget-pr-search")
                }
                if surface == .home {
                    if size.width >= 160 { connectionAction }
                    if !tiny { gitButton }
                }
            }
            .frame(height: surface == .thread ? (size.height < 200 ? 40 : 59) : nil)
            if canSearch && searching {
                TextField("Find pull requests", text: $query)
                    .textFieldStyle(.plain).astraKeyboardFocus()
                    .focused($typing)
                    .onExitCommand { searching = false; query = "" }
                    .padding(5).background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityIdentifier("widget-pr-search-field")
            }
            AstraScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    if verified.isEmpty && pending.isEmpty {
                        Text(emptyMessage).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 5)
                    }
                    // Keep each pull in one ForEach as it resolves. Moving a
                    // stable ID between two lazy groups can retain the pending
                    // button (and its accessibility value) after verification.
                    ForEach(verified + pending) { row in
                        VStack(spacing: 1) {
                            if !verified.isEmpty && row.id == pending.first?.id {
                                Divider().padding(.vertical, 4)
                            }
                            button(row)
                        }
                    }
                    if partial { Text("Some links are unavailable.").font(.astra(.caption)).foregroundStyle(.secondary) }
                    if surface == .home && size.width < 160 {
                        HStack(spacing: 2) {
                            connectionAction
                            if tiny { gitButton }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(filter)
        }
        .font(.astra(.callout))
        .widgetCount(size.width >= 276 ? rows.count : 0, label: "Session pull requests")
    }

    private var emptyMessage: String {
        if rows.isEmpty { return partial ? "Loading pull requests…" : "No pull requests in this session." }
        guard let filter else { return "No matching pull requests." }
        if !searchTerm.isEmpty { return "No matches in \(filter.rawValue)." }
        return "No \(filter.rawValue.lowercased()) pull requests."
    }

    private func threadMenu(total: Int, counts: [GitHubPullState: Int]) -> some View {
        var items = [AstraMenuItem("All · \(total)", selected: filter == nil) { choice = nil }]
        items += GitHubPullState.allCases.map { state in
            AstraMenuItem("\(state.rawValue) · \(counts[state, default: 0])", icon: state.octicon,
                          selected: filter == state) { choice = state }
        }
        items.append(.separator)
        if canRefresh {
            items.append(AstraMenuItem("Refresh pull requests", icon: "refresh",
                                       enabled: !rows.contains(where: \.loading), action: refresh))
        }
        items.append(AstraMenuItem("Show local Git changes", icon: "git-branch", action: showGit))
        items.append(AstraMenuItem("GitHub settings", icon: "settings-github", action: settings))
        let count = filter.map { counts[$0, default: 0] } ?? total
        return AstraMenu("Filter pull requests", value: "\(filter?.rawValue ?? "All"), \(count)", items: items) {
            AgentRailHeading(title: "Git", icon: "git-pull-request", count: count, filter: filter?.rawValue ?? "")
        }
        .accessibilityIdentifier("agent-rail-git-filter")
        .help("Filter pull requests, inspect local changes or manage GitHub access")
    }

    private func filterButton(_ state: GitHubPullState, count: Int) -> some View {
        let selected = filter == state
        return PullRequestButton(title: state.rawValue, identifier: "widget-pr-filter-" + state.rawValue.lowercased(),
                                 selected: selected, value: String(count),
                                 help: "\(state.rawValue) · \(count)", action: { choice = state }) {
            HStack(spacing: 4) {
                AstraIcon(state.octicon, size: compact ? 14 : 16)
                if size.width >= 390 { Text(state.rawValue) }
                if size.width >= 133 {
                    Text(count > 99 ? "99+" : String(count)).monospacedDigit()
                        .font(.astra(.subheadline, weight: selected ? .semibold : .medium))
                }
            }
            .padding(.horizontal, compact ? 2 : 7)
            .frame(minWidth: 23, minHeight: compact ? 23 : 26)
            .foregroundStyle(selected ? AstraStyle.text : AstraStyle.muted)
        }
    }

    private var gitButton: some View {
        AstraIconButton("Show Git", icon: "git-branch", size: 15, help: "Show local Git changes", action: showGit)
            .accessibilityIdentifier("widget-pr-git")
    }

    @ViewBuilder private var connectionAction: some View {
        if canRefresh {
            let loading = rows.contains(where: \.loading)
            PullRequestButton(title: "Refresh pull requests", identifier: "widget-pr-refresh", action: refresh) {
                ZStack {
                    AstraIcon("refresh", size: 15).opacity(loading ? 0 : 1)
                    AstraRefreshIndicator(refreshing: loading, label: "Refreshing pull requests")
                }.frame(width: 26, height: 26)
            }.disabled(loading)
        } else {
            AstraIconButton("GitHub settings", icon: "settings-github", size: 16,
                            help: "Manage GitHub access", action: settings)
                .accessibilityIdentifier("widget-pr-settings")
        }
    }

    private func button(_ row: GitPullRequestRow) -> some View {
        let detail = [row.id.displayName, row.agent].compactMap { $0 }.joined(separator: " · ")
        let icon = row.summary?.statusIcon ?? (row.loading ? "clock-3" : "circle-help")
        return PullRequestButton(title: "View " + row.id.label, identifier: "widget-pr-" + row.id.label,
                                 value: [row.status, row.summary?.title, row.agent].compactMap { $0 }.joined(separator: ", "),
                                 help: row.help, action: { open(row.id) }) {
            if surface == .thread {
                AgentRailPull(row: row, icon: icon, compact: size.height < 200)
            } else {
                widgetRow(row, icon: icon, detail: detail)
            }
        }
    }

    private func widgetRow(_ row: GitPullRequestRow, icon: String, detail: String) -> some View {
        HStack(spacing: compact ? 4 : 8) {
            AstraIcon(icon, size: compact ? 14 : 16).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                if let summary = row.summary, size.width >= 142 {
                    Text(verbatim: summary.title).font(.astra(.callout, weight: .medium)).lineLimit(1)
                    Text(verbatim: detail).lineLimit(1).truncationMode(.middle)
                        .font(.astra(.caption)).foregroundStyle(.secondary)
                } else {
                    Text(verbatim: row.id.displayName).lineLimit(1).truncationMode(.middle)
                    if !compact {
                        Text(verbatim: row.status).font(.astra(.caption)).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
            if row.stale {
                AstraIcon("triangle-alert", size: 13)
            } else if size.width >= 325, let plus = row.summary?.additions, let minus = row.summary?.deletions {
                GitDelta(plus: plus, minus: minus).font(.astra(.subheadline))
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, compact ? 2 : 7).padding(.vertical, compact ? 3 : 6)
        .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
    }
}
