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
                Label("GitHub", systemImage: "arrow.triangle.pull").font(.headline)
                account
                if let issue = reader.issue {
                    Text(issue.localizedDescription).foregroundStyle(.orange).accessibilityIdentifier("github-issue")
                }
                Divider()
                TextField("PR URL or owner/repo#123", text: $reference)
                    .accessibilityIdentifier("github-pull-reference")
                if !reference.isEmpty {
                    if let pull = GitHubPull(reference, site: reader.connection?.account.registration.site ?? site) {
                        Button("Show \(pull.label)") { reader.selected = pull; reference = "" }
                    } else {
                        Text("Include the host, owner and repository to identify this PR.").foregroundStyle(.secondary)
                    }
                }
                if let pull = reader.selected {
                    if let head = reader.notified, head.pull == pull {
                        Text("Notification for \(head.sha)").font(.caption.monospaced()).textSelection(.enabled)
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
            Button("Disconnect", role: .destructive) { reader.disconnect() }
            Link("Review or revoke on GitHub", destination: connected.account.registration.site.origin
                .appending(path: "settings/apps/authorizations"))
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
            Text("Ask your administrator for a GitHub App client ID with device flow enabled and read access to selected repositories, PRs, checks, statuses and metadata.")
                .foregroundStyle(.secondary)
            TextField("Read-only app client ID", text: $client).accessibilityIdentifier("github-client-id")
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
            DisclosureGroup("Pull requests (\(items.count))") {
                ForEach(items) { item in
                    GitHubCard(workspace: workspace, pull: item.id, target: item.target)
                }
            }.accessibilityIdentifier("github-pull-requests")
        } else if !summary, let message = agent?.messages.last, GitHubPull.ambiguous(in: message.text) {
            Button("Which repository? Enter owner/repo#number in GitHub…") {
                workspace.showGitHubPanel()
            }.buttonStyle(.link)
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
            Text(pull.label).font(.callout.weight(.semibold)).textSelection(.enabled)
            Link("Open on GitHub", destination: pull.url).accessibilityIdentifier("github-open-pr")
            if let connection = reader.connection, connection.account.registration.site == pull.site {
                Text("Reading as @\(connection.identity.user.login)").font(.caption).foregroundStyle(.secondary)
                if let result = reader.snapshot(pull) {
                    GitHubSnapshotDetails(reader: reader, pull: pull, result: result)
                    if let target {
                        Button(reader.watching(pull) ? "Stop updates" : "Notify me of changes") {
                            Task {
                                if !workspace.notices.enabled && !reader.watching(pull) {
                                    await workspace.notices.setEnabled(true)
                                }
                                if connection == reader.connection {
                                    reader.watch(pull, target: target, notices: workspace.notices)
                                }
                            }
                        }
                        if reader.watching(pull) {
                            Text("Checks for changes while visible.").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Button(reader.refreshing == pull ? "Refreshing…" : "Refresh") { reader.refresh(pull) }
                    .disabled(reader.busy).accessibilityIdentifier("github-refresh")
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

}

struct GitHubSnapshotDetails: View {
    let reader: CompanionGitHubReader
    let pull: GitHubPull
    let result: GitHubSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(result.title).font(.headline)
            Text("\(result.state) · \(result.source) → \(result.destination)")
            Text("Observed head \(result.key.sha.prefix(10))").font(.caption.monospaced()).help(result.key.sha)
            Text("Updated \(result.updated)").font(.caption)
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
        DisclosureGroup("\(label) · \(values.isEmpty ? "None reported" : String(values.count))") {
            ForEach(values.indices, id: \.self) { index in
                Text(values[index]).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
