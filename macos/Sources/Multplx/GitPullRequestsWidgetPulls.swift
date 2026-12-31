import SwiftUI

/// The host's graph is the sole source of session links. A selected checkout,
/// a previously browsed repository and an active account cannot add a row.
struct GitPullRequestScope: Hashable {
    let home, owner, session: String

    @MainActor init?(_ workspace: Workspace) {
        guard workspace.host.hasLiveSnapshot, let snapshot = workspace.host.snapshot,
              let root = snapshot.main, root.id == workspace.displayedSessionID,
              snapshot.workspaceSessionID == nil || snapshot.workspaceSessionID == root.id else { return nil }
        home = snapshot.homeID
        owner = snapshot.ownerID
        session = root.id
    }

    /// A detected CLI login alone does not establish that an arbitrary
    /// Enterprise host is GitHub. Keep links to confirmed inactive hosts
    /// discoverable while the reader still requires the matching account.
    @MainActor static func confirmedSites(_ reader: CompanionGitHubReader) -> Set<GitHubSite> {
        var sites = Set(reader.accounts.compactMap { reader.connectedAccount(for: $0)?.account.registration.site })
        if let active = reader.connection { sites.insert(active.account.registration.site) }
        return sites
    }

    static func isGitHub(_ site: GitHubSite, confirmed: Set<GitHubSite>) -> Bool {
        site.kind != .server || confirmed.contains(site)
    }

    @MainActor func references(in workspace: Workspace) -> [SessionPullRequest] {
        guard self == Self(workspace) else { return [] }
        let sites = Self.confirmedSites(workspace.github)
        return workspace.host.sessionPullRequests.filter { Self.isGitHub($0.pull.site, confirmed: sites) }
    }

    @MainActor func contains(_ pull: GitHubPull, in workspace: Workspace) -> Bool {
        self == Self(workspace)
            && Self.isGitHub(pull.site, confirmed: Self.confirmedSites(workspace.github))
            && workspace.host.sessionPullRequests.contains { $0.pull == pull }
    }
}

extension GitPullRequestRow {
    @MainActor static func read(_ pull: GitHubPull, agent: String?, using reader: CompanionGitHubReader) -> Self {
        let allowed = reader.canRead(pull)
        let summary = allowed ? reader.sessionSummary(pull) : nil
        let issue: String?
        if allowed {
            issue = reader.sessionIssue(pull)?.localizedDescription
        } else if reader.connection?.account.registration.site == pull.site {
            issue = "Check GitHub App installation access to \(pull.repo)."
        } else {
            issue = "Connect \(pull.site.host) in GitHub settings to read this pull request."
        }
        return Self(id: pull, agent: agent, summary: summary, stale: summary != nil && issue != nil,
                    issue: issue, loading: allowed && reader.sessionLoading(pull))
    }
}

/// Both presentations use the same reader. Keep the covered Home widget
/// paused when a chat is visible, and the mounted chat paused under Settings.
enum GitWidgetSurface {
    case home, thread

    @MainActor func isVisible(in workspace: Workspace) -> Bool {
        switch self {
        case .home: workspace.sheet == nil
        case .thread: workspace.sheet?.agent != nil && !workspace.filePreviews.isPresented
        }
    }
}

@MainActor struct GitWidgetPulls: View {
    let context: WidgetContext
    let surface: GitWidgetSurface
    let showGit: () -> Void
    @Environment(\.scenePhase) private var phase
    @Environment(\.isEnabled) private var enabled
    private var workspace: Workspace { context.workspace }

    var body: some View {
        if !context.stale, let scope = GitPullRequestScope(workspace) {
            let references = scope.references(in: workspace)
            if context.collapsed {
                let count = references.count
                Text(count == 1 ? "1 PR" : "\(count) PRs").lineLimit(1)
                    .accessibilityLabel("\(count) session pull requests")
            } else {
                list(scope, references: references).id(scope)
            }
        } else {
            VStack(alignment: .leading) {
                if surface == .thread { AgentRailHeading(title: "Git", icon: "git-pull-request") }
                Text(context.collapsed ? "Unavailable" : "Reconnect to see pull requests.").foregroundStyle(.secondary)
            }
        }
    }

    private func list(_ scope: GitPullRequestScope, references: [SessionPullRequest]) -> some View {
        let reader = workspace.github
        let pulls = references.map(\.pull)
        let names = Dictionary(uniqueKeysWithValues: (workspace.host.snapshot?.agents ?? []).map { ($0.id, $0.name) })
        let rows = references.map { GitPullRequestRow.read($0.pull, agent: names[$0.conversationID], using: reader) }
        let active = enabled && !workspace.demo && phase == .active && surface.isVisible(in: workspace)
        let key = reader.liveKey(sessionID: scope.session, pulls: pulls, active: active)
        return GitPullRequestList(rows: rows, partial: workspace.host.sessionPullRequestsTruncated, size: context.size,
                                  canRefresh: !workspace.demo && pulls.contains(where: reader.canRead),
                                  showGit: showGit, settings: workspace.showGitHubPanel, refresh: {
            guard scope == GitPullRequestScope(workspace), key.account == reader.connection?.account else { return }
            reader.refreshSession(scope.references(in: workspace).map(\.pull))
        }, open: { pull in
            guard scope.contains(pull, in: workspace) else { return }
            context.showInspector(style: .reader) { close in
                GitPullRequestInspector(workspace: workspace, scope: scope, pull: pull, close: close)
            }
        }, surface: surface)
        .task(id: key) {
            guard scope == GitPullRequestScope(workspace), key.account == reader.connection?.account else { return }
            await reader.observe(pulls: pulls, active: active)
        }
    }
}

@MainActor struct GitPullRequestInspector: View {
    let workspace: Workspace
    let scope: GitPullRequestScope
    let pull: GitHubPull
    let close: () -> Void
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL

    var body: some View {
        if scope.contains(pull, in: workspace) {
            let reader = workspace.github
            let active = !workspace.demo && phase == .active
            let key = reader.liveKey(sessionID: scope.session, pulls: [pull], active: active)
            let readable = !workspace.demo && reader.canRead(pull)
            let row = GitPullRequestRow.read(pull, agent: nil, using: reader)
            let details = readable ? reader.sessionDetails(pull) : nil
            let connection = reader.connection(for: pull.site)
            let submit: ((PullAction) async throws -> Void)? = details.flatMap { value in
                guard connection?.account.registration.usesCLI == true, !workspace.demo else { return nil }
                return { action in
                    try await reader.perform(action, key: value.snapshot.key, generation: key.generation) {
                        !workspace.demo && scope.contains(pull, in: workspace)
                    }
                }
            }
            GitPullRequestViewer(row: row, details: details,
                                 canRead: readable, settings: {
                guard scope.contains(pull, in: workspace) else { return }
                close()
                workspace.showGitHubPanel()
            }, refresh: {
                guard scope.contains(pull, in: workspace), key.account == reader.connection?.account else { return }
                reader.refreshSession([pull], focused: true)
            }, openExternal: {
                if scope.contains(pull, in: workspace) { openURL(pull.url) }
            }, close: close, login: connection?.identity.user.login, perform: submit)
            .id(key.generation)
            .task(id: key) {
                guard scope.contains(pull, in: workspace), key.account == reader.connection?.account else { return }
                await reader.observe(pulls: [pull], active: active, focused: true)
            }
        } else {
            HStack {
                Text("This pull request is no longer available in this session.").foregroundStyle(.secondary)
                Spacer()
                AstraIconButton("Close viewer", icon: "x", action: close)
                    .accessibilityIdentifier("pr-viewer-close")
            }
        }
    }
}
