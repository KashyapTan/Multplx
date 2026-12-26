import SwiftUI

@MainActor struct GitWidgetPulls: View {
    let workspace: Workspace
    let agent: NativeAgent
    let origin: String?
    @State private var expanded: GitHubPull?

    private var reader: CompanionGitHubReader { workspace.github }
    private var repository: GitHubRepository? { origin.flatMap(GitHubRepository.init) }
    private var mentions: [GitHubPull] {
        GitWidgetMentions.links(agent: agent, evidence: workspace.host.snapshot?.evidence ?? [],
                                site: repository?.site ?? reader.connection?.account.registration.site ?? (try? GitHubSite("github.com")))
    }

    private var list: GitHubOpenPulls? {
        guard let result = reader.discovery, result.account == reader.connection?.account,
              result.repository == repository else { return nil }
        return result
    }

    var body: some View {
        let links = mentions
        let otherLinks = GitWidgetMentions.outsideList(links, list: list)
        VStack(alignment: .leading, spacing: 9) {
            if let connection = reader.connection {
                Button("@\(connection.identity.user.login) on \(connection.account.registration.site.host)") {
                    workspace.showGitHubPanel()
                }
                .buttonStyle(.link).help("Open GitHub settings")
                if let repository, connection.account.registration.site == repository.site {
                    if connection.account.registration.usesCLI && !reader.allowed.contains(repository) {
                        Button("Select \(repository.name) in GitHub settings…") { workspace.showGitHubPanel() }
                            .buttonStyle(.link)
                    } else {
                        discovery(repository, mentions: links)
                    }
                } else {
                    Text("Choose a checkout on this GitHub host to load open pull requests.").foregroundStyle(.secondary)
                }
            } else {
                Button("Open GitHub reader…") { workspace.showGitHubPanel() }.buttonStyle(.link)
                Text("Sign in to check pull requests. Links work without signing in.").foregroundStyle(.secondary)
            }
            if let issue = reader.issue { Text(issue.localizedDescription).foregroundStyle(.orange) }
            if !otherLinks.isEmpty {
                Divider()
                Text("Mentioned in conversation").font(.astra(.headline))
                    .help("Recent messages and verified summaries. A mention doesn’t establish a branch link.")
                ForEach(otherLinks, id: \.self) { pull in
                    card(pull, title: nil, mentioned: false)
                }
            }
            if agent.historyTruncated { Text("Earlier history unavailable.").font(.astra(.caption)) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: reader.connection?.account) { _, _ in expanded = nil }
    }

    @ViewBuilder private func discovery(_ repo: GitHubRepository, mentions: [GitHubPull]) -> some View {
        let label = list == nil ? "Load open pull requests" : "Refresh open pull requests"
        let reviewed = reader.connection
        let session = workspace.displayedSessionID
        Button {
            guard workspace.displayedSessionID == session, reader.connection == reviewed else { return }
            reader.discover(repo)
        } label: {
            HStack {
                WidgetSymbol(list == nil ? .pullRequest : .retry, label: label)
                VStack(alignment: .leading, spacing: 3) {
                    if list == nil { Text("Load open pull requests").font(.astra(.callout, weight: .medium)) }
                    Text(repo.name).lineLimit(1).truncationMode(.middle)
                }
            }
            .frame(minHeight: 22).contentShape(Rectangle())
        }
        .disabled(reader.busy || workspace.demo)
        .accessibilityLabel(label).accessibilityValue(repo.name).help("\(label) for \(repo.name)")
        if let list {
            TimelineView(.periodic(from: list.observed, by: 60)) { time in
                let stale = time.date.timeIntervalSince(list.observed) > 180 || reader.issue != nil
                Text("\(stale ? "Stale. Checked" : "Checked") \(list.observed.formatted())")
                    .font(.astra(.caption)).foregroundStyle(stale ? Color.orange : Color.secondary)
            }
            if list.items.isEmpty { Text("No open pull requests.").foregroundStyle(.secondary) }
            if list.more { Text("First \(list.items.count) shown.").foregroundStyle(.secondary) }
            ForEach(list.items) { item in
                card(item.id, title: item.title, mentioned: mentions.contains(item.id))
            }
        }
    }

    private func card(_ pull: GitHubPull, title: String?, mentioned: Bool) -> some View {
        let snapshot = reader.snapshot(pull)
        let session = workspace.displayedSessionID
        let isOpen = expanded == pull && snapshot != nil
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Link(destination: pull.url) {
                    Text(verbatim: pull.label).font(.astra(.callout, weight: .medium)).foregroundStyle(.tint)
                }.accessibilityLabel("Open \(pull.label) on GitHub")
                    .help("Open this pull request on GitHub")
                Spacer(minLength: 0)
                if let connection = reader.connection, connection.account.registration.site == pull.site {
                    Button {
                        guard workspace.displayedSessionID == session, connection == reader.connection else { return }
                        expanded = pull
                        reader.refresh(pull)
                    } label: {
                        let busy = reader.refreshing == pull
                        WidgetSymbol(busy ? .pending : .retry, label: busy ? "Refreshing" : "Refresh details")
                            .frame(width: 22, height: 22).contentShape(Rectangle())
                    }
                    .disabled(reader.busy || workspace.demo)
                    .help("Refresh pull request details, reviews and checks")
                    .accessibilityLabel("Refresh pull request details")
                    .accessibilityValue(pull.label)
                }
            }
            if !isOpen, let title { Text(verbatim: title).lineLimit(3) }
            if mentioned { Text("Mentioned in conversation").font(.astra(.caption)).foregroundStyle(.secondary) }
            if let snapshot {
                if !isOpen {
                    Text("Checked \(snapshot.observed.formatted())").font(.astra(.caption)).foregroundStyle(.secondary)
                }
                DisclosureGroup(isOpen ? "Details" : snapshot.state, isExpanded: Binding(get: {
                    expanded == pull
                }, set: { expanded = $0 ? pull : nil })) {
                    GitHubSnapshotDetails(reader: reader, pull: pull, result: snapshot)
                }
                .help(isOpen ? "Hide pull request details" : "Show pull request details")
                .accessibilityLabel("Details for \(pull.label)")
                .accessibilityValue(snapshot.state)
            }
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 8))
    }
}
