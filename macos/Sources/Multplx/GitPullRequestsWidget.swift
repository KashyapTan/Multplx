import SwiftUI

@MainActor struct GitPullRequestsWidget: View {
    let context: WidgetContext
    var surface: GitWidgetSurface = .home
    @State private var choice: NativeTarget?
    @State private var pulls = true
    @State private var observation: GitObservation?
    @State private var failure: String?
    @State private var reload = UUID()
    @State private var statusOnly: GitWidgetScope?
    @State private var loading = false

    private var workspace: Workspace { context.workspace }
    private var host: NativeHostStore { workspace.host }
    private var agents: [NativeAgent] {
        guard let snapshot = host.snapshot else { return [] }
        return snapshot.agents.filter { !$0.archived && $0.target.ownerID == snapshot.ownerID }
    }
    private var agent: NativeAgent? {
        if let choice { return agents.first { $0.target.belongsToAssignment(choice) } }
        return host.snapshot?.main
    }
    private var scope: GitWidgetScope? {
        GitWidgetScope.requested(host: host, agent: agent, collapsed: context.collapsed,
                                 stale: context.stale, demo: workspace.demo)
    }

    private func title(_ agent: NativeAgent) -> String {
        let name = host.snapshot?.projects.first { $0.id == agent.projectID }?.displayName
        if agent.target.taskID == "main" { return name ?? "Main conversation" }
        return name.map { "\($0) / \(agent.name)" } ?? agent.name
    }

    private var current: GitObservation? {
        observation?.scope == scope ? observation : nil
    }

    var body: some View {
        if pulls {
            GitWidgetPulls(context: context, surface: surface) { pulls = false }
        } else if context.collapsed {
            ViewThatFits(in: .horizontal) {
                Text(summary).fixedSize()
                Text(agent?.target.taskID == "main" && observation == nil ? "Main" : summary).lineLimit(1)
            }.accessibilityLabel(summary)
        } else {
            AstraScrollView {
                VStack(alignment: .leading, spacing: context.compact ? 6 : 10) {
                    if surface == .thread { AgentRailHeading(title: "Git", icon: "git-branch") }
                    header
                    if context.stale || !host.hasLiveSnapshot {
                        Text("Reconnect the workspace to inspect Git.").foregroundStyle(.secondary)
                    } else if let agent {
                        if let current {
                            details(current)
                        } else if agent.projectID == nil {
                            Text("Choose an assignment above or a project in Settings.")
                                .foregroundStyle(.secondary)
                        } else if !loading, let failure {
                            Text(failure).foregroundStyle(.secondary)
                            if let scope, scope != statusOnly {
                                Button("Check status only") { statusOnly = scope; reload = UUID() }
                                    .astraButtonStyle(.link)
                            }
                        } else if workspace.demo {
                            Text("Checkout unavailable in this preview.").foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Assignment changed. Choose a current checkout.").foregroundStyle(.secondary)
                    }
                }
                .font(.astra(.callout))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .task(id: Refresh(scope: scope, reload: reload)) { await refresh(scope) }
        }
    }

    private var summary: String {
        guard !context.stale, let observation, observation.scope.target == agent?.target,
              observation.scope.current(host) else { return agent.map(title) ?? "Unavailable" }
        return observation.data.comparison == .status ? observation.data.status : observation.data.fileCount
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            if context.size.width < 138 {
                checkoutMenu
                controls
            } else {
                HStack(spacing: 4) {
                    checkoutMenu
                    controls
                }
            }
        }
    }

    private var checkoutMenu: some View {
        let current = agent
        let available = agents
        let checkouts = available.map { item in
            AstraMenuItem(title(item), selected: item.target == current?.target) {
                guard agents.contains(where: { $0.target == item.target }) else { return }
                choice = item.target.taskID == "main" ? nil : item.target
            }
        }
        return AstraMenu("Checkout", value: current.map(title) ?? "Choose checkout", style: .compact, items: checkouts)
            .id(available.map(\.target))
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .help("Choose a checkout to inspect")
            .accessibilityIdentifier("widget-git-checkout")
    }

    private var controls: some View {
        HStack(spacing: 4) {
            let label = "Show pull requests"
            Button { pulls = true } label: {
                HStack(spacing: 4) {
                    AstraIcon(GitHubPullState.open.octicon, size: 15)
                    if context.size.width >= 295 { Text("Pull requests").font(.astra(.callout)) }
                }
                .frame(minWidth: 22, minHeight: 22).contentShape(Rectangle())
            }
            .accessibilityLabel(label).help(label)
            if scope != nil {
                Button { statusOnly = nil; reload = UUID() } label: {
                    ZStack {
                        WidgetSymbol(.retry, label: "Refresh local Git status").opacity(loading ? 0 : 1)
                        AstraRefreshIndicator(refreshing: loading, label: "Refreshing Git status")
                    }
                    .frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .disabled(loading)
                .accessibilityLabel("Refresh local Git status").help("Refresh local Git status")
            }
        }.fixedSize()
    }

    @ViewBuilder private func details(_ value: GitObservation) -> some View {
        let data = value.data
        HStack(spacing: 5) {
            WidgetSymbol(.branch, label: "Branch").foregroundStyle(.secondary)
            Text(verbatim: data.branchLabel).font(.astra(.headline)).lineLimit(1).truncationMode(.middle)
                .help(data.branchLabel).textSelection(.enabled)
            Spacer(minLength: 0)
            if context.compact && data.conflicts > 0 {
                WidgetSymbol(.warning, label: "Working tree, " + data.status).foregroundStyle(.orange)
            }
        }
        changesButton(value)
        if data.comparison == .status {
            Text("Refresh to load file totals.").foregroundStyle(.secondary)
        }
        if !context.compact {
            LabeledContent("Working tree", value: data.status).font(.astra(.callout))
            AstraDisclosure("Commit IDs") {
                GitRevisions(data: data)
            }
        } else if data.untracked > 0 || data.conflicts > 0 {
            Text(data.conflicts > 0 ? "Resolve conflicts in the checkout." : "Also has untracked files.")
                .font(.astra(.caption)).foregroundStyle(.secondary)
        }
        Text("Checked \(value.observed.formatted())")
            .help("Checked \(value.observed.formatted()). Submodules excluded.")
            .font(.astra(.caption)).foregroundStyle(.secondary)
        if value.scope.managed {
            ProjectWorkReview(target: value.scope.target).astraButtonStyle(.link).environment(host)
        }
    }

    private func changesButton(_ value: GitObservation) -> some View {
        let data = value.data
        return Button {
            context.showInspector { close in
                GitChangesInspector(host: host, initial: value, onClose: close)
            }
        } label: {
            HStack(spacing: 6) {
                WidgetSymbol(.changes, label: "Open Changes")
                Text(data.actionTitle).font(.astra(.callout, weight: .medium))
                Spacer(minLength: 0)
                AstraIcon("chevron-right", size: 12)
            }
            .padding(6).background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 7))
        }
        .accessibilityLabel("Open Changes")
        .accessibilityValue(data.comparison == .status ? data.status :
            "\(data.comparison.title), \(data.fileCount), \(data.additions) additions, \(data.deletions) deletions")
        .help("Open Changes for \(data.comparison.title). \(data.status). Submodules excluded.")
    }

    private struct Refresh: Equatable {
        let scope: GitWidgetScope?
        let reload: UUID
    }

    private func refresh(_ scope: GitWidgetScope?) async {
        guard !Task.isCancelled else { return }
        failure = nil
        if observation?.scope != scope { observation = nil }
        loading = scope != nil
        guard let scope else { return }
        defer { if !Task.isCancelled { loading = false } }
        do {
            observation = try await scope.read(host, comparison: scope == statusOnly ? .status : scope.initial)
        } catch {
            guard !Task.isCancelled, scope.current(host) else { return }
            observation = nil
            failure = error.localizedDescription
        }
    }
}

struct GitRevisions: View {
    let data: GitChanges
    var full = false
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            revision("HEAD", data.head)
            if let base = data.base { revision("Base", base) }
        }.font(.astra(.caption)).foregroundStyle(.secondary)
    }

    private func revision(_ label: String, _ sha: String) -> some View {
        HStack(spacing: 5) {
            Text(verbatim: label + " " + (full ? sha : String(sha.prefix(10))))
                .lineLimit(full ? nil : 1).help(sha).accessibilityLabel("\(label) \(sha)")
                .textSelection(.enabled)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(sha, forType: .string)
            } label: {
                WidgetSymbol(.copy, label: "Copy full \(label) commit ID")
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .astraButtonStyle(.plain)
            .help("Copy the full \(label) commit ID")
            .accessibilityLabel("Copy full \(label) commit ID")
            .accessibilityValue(sha)
        }
    }
}

struct GitDelta: View {
    let plus, minus: Int
    var body: some View {
        HStack(spacing: 5) {
            Text("+\(plus)").foregroundStyle(.green)
            Text("−\(minus)").foregroundStyle(.red)
        }.monospacedDigit().accessibilityElement(children: .combine)
    }
}
