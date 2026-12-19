import SwiftUI

struct CompanionGitHubView: View {
    let workspace: Workspace
    @State private var kind: GitHubSite.Kind = .cloud
    @State private var address = ""
    @State private var client = ""
    @State private var reference = ""

    private var reader: CompanionGitHubReader { workspace.github }
    private var site: GitHubSite? { try? GitHubSite(kind == .cloud ? "github.com" : address, kind: kind) }
    private var registration: GitHubRegistration? {
        guard let site else { return nil }
        return try? GitHubRegistration(site: site, client: client)
    }

    var body: some View {
        AstraScrollView {
            VStack(alignment: .leading, spacing: 12) {
                account
                if let issue = reader.issue {
                    Text(issue.localizedDescription).foregroundStyle(.orange).accessibilityIdentifier("github-issue")
                }
                Divider()
                HStack(spacing: 8) {
                    AstraIcon("git-pull-request").foregroundStyle(.secondary)
                    TextField("PR URL or owner/repo#123", text: $reference)
                        .accessibilityIdentifier("github-pull-reference")
                }
                if !reference.isEmpty {
                    if let pull = GitHubPull(reference, site: reader.connection?.account.registration.site ?? site) {
                        Button("Show \(pull.label)") { reader.selected = pull; reference = "" }
                    } else {
                        Text("Include the host, owner and repository to identify this PR.").foregroundStyle(.secondary)
                    }
                }
                if let pull = reader.selected {
                    if let head = reader.notified, head.pull == pull {
                        HStack(spacing: 6) {
                            AstraIcon("bell-dot", size: 14)
                            Text("Notification for \(head.sha)").font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                    GitHubCard(workspace: workspace, pull: pull, target: nil)
                }
                CompanionGitHubCards(workspace: workspace, agent: workspace.host.snapshot?.main, summary: true)
            }.padding().frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
        .onChange(of: kind) { _, _ in address = ""; client = "" }
    }

    @ViewBuilder private var account: some View {
        if let connected = reader.connection {
            identity(connected)
            HStack(spacing: 14) {
                Button("Disconnect", role: .destructive) { reader.disconnect() }
                Link("Review or revoke on GitHub", destination: connected.account.registration.site.origin
                    .appending(path: "settings/apps/authorizations"))
            }
        } else if reader.removal != nil {
            Text("Local credentials still need removal.")
            Button("Retry Keychain removal") { reader.disconnect() }.disabled(reader.busy)
        } else if let pending = reader.candidate {
            identity(pending)
            Text("Confirm this account and GitHub App to save authorization in Keychain.")
            HStack {
                Button("Connect") { reader.confirm() }
                Button("Cancel") { reader.cancel() }
            }.disabled(reader.busy)
        } else if reader.busy {
            if let device = reader.device {
                Text("Enter this code only on \(device.url.host ?? "GitHub").")
                Text(device.code).font(.title2.monospaced()).textSelection(.enabled)
                Button("Open GitHub sign-in") { NSWorkspace.shared.open(device.url) }
                Text("Waiting for authorization…")
            } else { ProgressView().controlSize(.small) }
            Button("Cancel") { reader.cancel() }
        } else {
            Picker("Host", selection: $kind) {
                ForEach(GitHubSite.Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.accessibilityIdentifier("github-host")
            if kind != .cloud {
                TextField(kind == .regional ? "tenant.ghe.com" : "Server 3.23 HTTPS host", text: $address)
            }
            HStack(spacing: 6) {
                TextField("Read-only app client ID", text: $client)
                    .accessibilityIdentifier("github-client-id")
                AstraInfoButton("GitHub App requirements") {
                    Text("Ask your administrator for the client ID of a read-only GitHub App with device authorization enabled.")
                    Text("Install it on selected repositories only.")
                }
                .accessibilityIdentifier("github-client-help")
            }
            Text("Read-only access to PRs, checks, commit statuses and metadata in selected repositories.")
                .foregroundStyle(.secondary)
            if let site {
                Text("Sign in at \(site.origin.absoluteString)\nRead from \(site.api.absoluteString)")
                    .font(.caption).textSelection(.enabled)
            }
            Button("Sign in with GitHub") {
                if let registration { reader.signIn(registration) }
            }.accessibilityIdentifier("github-sign-in").disabled(registration == nil || workspace.demo)
            if let registration, let account = reader.saved(registration) {
                Button("Reconnect saved account \(String(account.id))") { reader.signIn(registration, resume: true) }
                    .disabled(workspace.demo)
            }
            if registration == nil { Text("PR links work without signing in.").font(.caption) }
        }
    }

    private func identity(_ connection: CompanionGitHubReader.Connection) -> some View {
        VStack(alignment: .leading) {
            Text("@\(connection.identity.user.login) · \(connection.account.registration.site.host)").bold()
            Text("\(connection.identity.app) · app \(String(connection.identity.appID))")
            Text("Client \(connection.account.registration.client)").font(.caption)
        }.textSelection(.enabled)
    }
}

struct CompanionGitHubCards: View {
    let workspace: Workspace
    let agent: NativeAgent?
    var summary = false

    private struct Item: Identifiable {
        let id: GitHubPull
        let target: NativeTarget
    }

    private var links: [Item] {
        guard let agent else { return [] }
        let snapshot = workspace.host.snapshot
        let agents = agent.target.taskID == "main" ? [agent] + (snapshot?.agents.filter { $0.target.taskID != "main" } ?? []) : [agent]
        let site = workspace.github.connection?.account.registration.site ?? (try? GitHubSite("github.com"))
        var seen = Set<GitHubPull>()
        var items: [Item] = []
        for chat in agents {
            let evidence = snapshot?.evidence.filter {
                $0.target?.conversationID == chat.target.conversationID && $0.target?.homeID == chat.target.homeID
            }.map(\.summary) ?? []
            for text in chat.messages.suffix(80).reversed().map(\.text) + evidence {
                for pull in GitHubPull.links(in: text, site: site) where seen.insert(pull).inserted {
                    items.append(Item(id: pull, target: chat.target))
                    if items.count == 30 { return items }
                }
            }
        }
        return items
    }

    var body: some View {
        let items = links.filter { !summary || $0.id != workspace.github.selected }
        if !items.isEmpty {
            DisclosureGroup {
                ForEach(items) { item in
                    GitHubCard(workspace: workspace, pull: item.id, target: item.target)
                }
            } label: {
                HStack(spacing: 6) {
                    AstraIcon("git-pull-request", size: 14)
                    Text("Pull requests (\(items.count))")
                }
            }
            .help("Show or hide pull requests from this conversation")
            .accessibilityIdentifier("github-pull-requests")
        } else if !summary, let message = agent?.messages.last, GitHubPull.ambiguous(in: message.text) {
            Button("Choose a repository in GitHub…") {
                workspace.showGitHubPanel()
            }
            .buttonStyle(.link)
            .help("Enter owner/repo#number to identify this pull request")
        }
    }
}

private struct GitHubAlertNotice: View {
    @ObservedObject var notices: Notices

    var body: some View {
        if !notices.enabled {
            Text("Also enables workspace alerts for questions and pull requests. Alerts include task titles.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct GitHubCard: View {
    let workspace: Workspace
    let pull: GitHubPull
    let target: NativeTarget?
    @Environment(\.scenePhase) private var phase
    private var reader: CompanionGitHubReader { workspace.github }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            header
            if let connection = reader.connection, connection.account.registration.site == pull.site {
                Text("Reading as @\(connection.identity.user.login)").font(.caption).foregroundStyle(.secondary)
                if let result = reader.snapshot(pull) {
                    GitHubSnapshotDetails(reader: reader, pull: pull, result: result)
                    if let target {
                        Button {
                            Task {
                                if !workspace.notices.enabled && !reader.watching(pull) {
                                    await workspace.notices.setEnabled(true)
                                }
                                if connection == reader.connection {
                                    reader.watch(pull, target: target, notices: workspace.notices)
                                }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                AstraIcon(reader.watching(pull) ? "bell-off" : "bell", size: 14)
                                Text(reader.watching(pull) ? "Stop updates" : "Notify me of changes")
                            }
                        }
                        .help("Check for changes while this pull request is visible")
                        if reader.watching(pull) {
                            Text("Checks for changes while visible.").font(.caption).foregroundStyle(.secondary)
                        } else {
                            GitHubAlertNotice(notices: workspace.notices)
                        }
                    }
                }
                if target != nil, let issue = reader.issue {
                    Text(issue.localizedDescription).foregroundStyle(.orange)
                }
            } else if target != nil {
                Button("Connect GitHub…") {
                    reader.selected = pull
                    workspace.showGitHubPanel()
                }
            } else {
                Text("Connect the matching GitHub host to read details.").foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        .task(id: phase == .active && reader.watching(pull)) {
            while !Task.isCancelled && phase == .active && reader.watching(pull) {
                do { try await Task.sleep(for: .seconds(90)) } catch { return }
                if let current = reader.snapshot(pull), current.observed.timeIntervalSinceNow < -80,
                   phase == .active, reader.watching(pull), !Task.isCancelled { reader.refresh(pull) }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(pull.label).font(.callout.weight(.semibold)).textSelection(.enabled)
            Spacer(minLength: 0)
            Link(destination: pull.url) {
                AstraIcon("open-external", size: 15)
                    .frame(width: 26, height: 26).contentShape(Rectangle())
            }
            .accessibilityLabel("Open \(pull.label) on GitHub")
            .help("Open \(pull.label) on GitHub")
            .accessibilityIdentifier("github-open-pr")
            if reader.connection?.account.registration.site == pull.site {
                Button { reader.refresh(pull) } label: {
                    Group {
                        if reader.refreshing == pull {
                            ProgressView().controlSize(.small)
                        } else {
                            AstraIcon("refresh", size: 15)
                        }
                    }
                    .frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .accessibilityLabel(reader.refreshing == pull ? "Refreshing…" : "Refresh")
                .accessibilityValue(pull.label)
                .help("Refresh \(pull.label)")
                .disabled(reader.busy).accessibilityIdentifier("github-refresh")
            }
        }
    }
}

struct GitHubSnapshotDetails: View {
    let reader: CompanionGitHubReader
    let pull: GitHubPull
    let result: GitHubSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(result.title).font(.headline)
            Text("\(result.state) · \(result.source) → \(result.destination)")
            HStack(spacing: 4) {
                Text("Observed head \(result.key.sha.prefix(10))").font(.caption.monospaced()).help(result.key.sha)
                AstraInfoButton("Pull request details") {
                    Text(result.key.sha).font(.callout.monospaced())
                    Text("Updated \(result.updated)")
                }
                .accessibilityIdentifier("github-head-details")
            }
            TimelineView(.periodic(from: result.observed, by: 60)) { timeline in
                let stale = reader.stale.contains(pull) || timeline.date.timeIntervalSince(result.observed) > 180
                Text("\(stale ? "Stale · " : "")Checked \(result.observed.formatted())")
                    .font(.caption).foregroundStyle(stale ? Color.orange : Color.secondary)
            }
            ForEach(result.warnings, id: \.self) { Text($0).foregroundStyle(.orange) }
            rows("Checks", result.checks)
            rows("Commit statuses", result.statuses)
            rows("Submitted reviews", result.reviews.map { review in
                let sha = review.commit.map { String($0.prefix(10)) } ?? "Unknown commit"
                let suffix = review.commit != nil && review.commit != result.key.sha ? " · older commit" : ""
                return "\(review.name) · \(review.state) · \(sha)\(suffix)"
            })
        }.textSelection(.enabled)
    }

    private func rows(_ label: String, _ values: [String]) -> some View {
        Group {
            if values.isEmpty {
                Text("\(label) · None reported").foregroundStyle(.secondary)
            } else {
                DisclosureGroup("\(label) · \(values.count)") {
                    ForEach(values.indices, id: \.self) { index in
                        Text(values[index]).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .help("Show or hide \(label.lowercased())")
            }
        }
    }
}
