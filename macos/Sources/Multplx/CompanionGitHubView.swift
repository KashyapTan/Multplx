import SwiftUI

struct CompanionGitHubView: View {
    let workspace: Workspace
    @Environment(\.openURL) private var openURL
    @State private var advanced = false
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
        .onChange(of: reader.device?.code) { _, _ in
            if let device = reader.device { openURL(device.url) }
        }
        .onChange(of: advanced) { _, expanded in
            if !expanded { kind = .cloud; client = "" }
        }
        .onChange(of: kind) { _, _ in address = ""; client = "" }
        .onChange(of: address) { _, _ in
            if !reader.busy && reader.connection == nil { reader.cancel() }
        }
    }

    @ViewBuilder private var account: some View {
        if let connected = reader.connection {
            let registration = connected.account.registration
            identity(connected)
            HStack(spacing: 14) {
                Button("Disconnect", role: .destructive) { reader.disconnect() }
                Link("Review or revoke on GitHub", destination: registration.site.origin
                    .appending(path: registration.usesCLI ? "settings/applications" : "settings/apps/authorizations"))
            }
            if registration.usesCLI {
                Text("Disconnect leaves GitHub CLI signed in. Revoking on GitHub affects other CLI sessions.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            GitHubAccessView(reader: reader, usesCLI: registration.usesCLI)
        } else if reader.removal != nil {
            Text("Local credentials still need removal.")
            Button("Retry Keychain removal") { reader.disconnect() }.disabled(reader.busy)
        } else if let pending = reader.candidate {
            identity(pending)
            Text(pending.account.registration.usesCLI
                 ? "Confirm this account to list organizations and repositories. Choose which repositories Multplx can read."
                 : "Confirm this account and GitHub App to save authorization in Keychain and list selected repositories.")
            HStack {
                Button("Connect") { reader.confirm(discoverAccess: true) }
                Button("Cancel") { reader.cancel() }
            }.disabled(reader.busy)
        } else if reader.busy {
            if let device = reader.device {
                Text("Enter this code only on \(device.url.host ?? "GitHub").")
                Text(device.code).font(.title2.monospaced()).textSelection(.enabled)
                Button("Open GitHub sign-in") { openURL(device.url) }
                Text("Waiting for authorization…")
            } else {
                ProgressView("Checking GitHub…").controlSize(.small)
            }
            Button("Cancel") { reader.cancel() }
        } else {
            signIn
        }
    }

    @ViewBuilder private var signIn: some View {
        let standard = site.map(reader.standard)
        let choice = advanced && !client.isEmpty ? registration : standard
        Button("Sign in with GitHub") {
            if let choice { reader.signIn(choice) }
        }.accessibilityIdentifier("github-sign-in").disabled(choice == nil || workspace.demo)
        if choice?.usesCLI == true {
            Text("Reuse the active GitHub CLI account on \(choice?.site.host ?? "GitHub") without copying credentials.")
        } else if let choice {
            if let account = reader.saved(choice) {
                Button("Reconnect saved account \(String(account.id))") { reader.signIn(choice, resume: true) }
                    .disabled(workspace.demo)
            }
            Button("Use existing GitHub CLI account") { reader.signIn(.init(cli: choice.site)) }
                .disabled(workspace.demo)
        }
        Text("Read-only pull requests, checks, commit statuses and metadata. PR links work without signing in.")
            .foregroundStyle(.secondary)
        if reader.issue == .cliMissing, let installer = URL(string: "https://cli.github.com/") {
            Link("Get GitHub CLI", destination: installer)
        }
        if let site, reader.issue == .cliLogin || reader.issue == .cliFailed {
            Text("Signing in changes the active GitHub CLI account on \(site.host). GitHub CLI requests its standard repository, organization and gist permissions, including write access. Multplx only reads data.")
            Text("GitHub CLI saves the login and may use a plain text file if secure storage is unavailable.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Continue in browser") { reader.signIn(.init(cli: site), login: true) }
                .disabled(workspace.demo).accessibilityIdentifier("github-cli-login")
        }
        Button { advanced.toggle() } label: {
            HStack {
                AstraIcon(advanced ? "chevron-down" : "chevron-right", size: 14)
                Text("Advanced · Enterprise or custom app")
            }
        }
        .accessibilityIdentifier("github-advanced")
        .accessibilityValue(advanced ? "Expanded" : "Collapsed")
        if advanced {
            Picker("Host", selection: $kind) {
                ForEach(GitHubSite.Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.accessibilityIdentifier("github-host")
            if kind != .cloud {
                TextField(kind == .regional ? "tenant.ghe.com" : "Enterprise Server HTTPS host", text: $address)
                Text("Start your organization’s SSO session before authorizing GitHub.").font(.caption)
            }
            HStack(spacing: 6) {
                TextField("Read-only app client ID", text: $client)
                    .accessibilityIdentifier("github-client-id")
                AstraInfoButton("GitHub App requirements") {
                    Text("Optional. Use your organization’s approved GitHub App with device authorization enabled.")
                    Text("Install it on selected repositories only.")
                }
                .accessibilityIdentifier("github-client-help")
            }
            if let site {
                Text("Sign in at \(site.origin.absoluteString)\nRead from \(site.api.absoluteString)")
                    .font(.caption).textSelection(.enabled)
                if !client.isEmpty && registration == nil {
                    Text("Enter a valid public client ID. Never paste a token or secret.").foregroundStyle(.orange)
                }
            } else {
                Text("Enter the exact HTTPS host without a path.").foregroundStyle(.secondary)
            }
        }
    }

    private func identity(_ connection: CompanionGitHubReader.Connection) -> some View {
        VStack(alignment: .leading) {
            Text("@\(connection.identity.user.login) · \(connection.account.registration.site.host)").bold()
            HStack {
                Text(connection.identity.app)
                if let appID = connection.identity.appID {
                    Text("App \(String(appID))").foregroundStyle(.secondary)
                        .help("Client \(connection.account.registration.client)")
                } else if let executable = reader.cliExecutable {
                    WorkspacePathButton(path: executable.path, actionLabel: "Copy GitHub CLI path", showsReviewButton: true)
                }
            }
        }.textSelection(.enabled)
    }
}

private struct GitHubAccessView: View {
    let reader: CompanionGitHubReader
    let usesCLI: Bool
    @State private var filter = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if reader.checkingAccess {
                ProgressView("Finding repositories…").controlSize(.small)
            } else {
                Button("Refresh access") { reader.refreshAccess() }.disabled(reader.busy)
            }
            if let access = reader.access {
                DisclosureGroup("Organizations (\(access.organizations.count))") {
                    ForEach(access.organizations, id: \.self) { Text($0) }
                }
                ForEach(AstraStringItem.rows(access.warnings)) { Text($0.text).foregroundStyle(.orange) }
                if usesCLI {
                    Text("Select repositories to read during this connection.").font(.caption)
                }
                if access.repositories.isEmpty {
                    Text("No repositories found. Check repository permissions and organization SSO.")
                } else {
                    TextField("Filter repositories", text: $filter)
                    let matches = access.repositories.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) }
                    ForEach(matches.prefix(12), id: \.self) { repository in
                        HStack {
                            if usesCLI {
                                Toggle(repository.name, isOn: Binding(get: { reader.allowed.contains(repository) },
                                    set: { reader.allow(repository, enabled: $0) }))
                            } else {
                                Text(repository.name)
                            }
                            Spacer()
                            Button("PRs") { reader.discover(repository) }
                                .disabled(usesCLI && !reader.allowed.contains(repository))
                                .accessibilityLabel("Show pull requests for \(repository.name)")
                        }.disabled(reader.busy)
                    }
                    if matches.count > 12 { Text("Showing 12 of \(matches.count). Filter to narrow the list.").font(.caption) }
                    if matches.isEmpty { Text("No matching repositories.") }
                }
            }
            if let list = reader.discovery {
                Text("Open pull requests · \(list.repository.name)").font(.headline)
                if list.items.isEmpty { Text("No open pull requests.") }
                ForEach(list.items) { item in
                    Button("#\(item.id.number) \(item.title)") { reader.selected = item.id }.buttonStyle(.link)
                }
                if list.more { Text("First \(list.items.count) shown.").font(.caption) }
            }
        }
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
            Text(notices.issue ?? "Also enables workspace alerts for questions and pull requests. Alerts include task titles.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct GitHubCard: View {
    let workspace: Workspace
    let pull: GitHubPull
    let target: NativeTarget?
    @Environment(\.scenePhase) private var phase
    @State private var checkingAlerts = false
    private var reader: CompanionGitHubReader { workspace.github }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            header
            if let connection = reader.connection, connection.account.registration.site == pull.site {
                Text("Reading as @\(connection.identity.user.login)").font(.caption).foregroundStyle(.secondary)
                if let result = reader.snapshot(pull) {
                    GitHubSnapshotDetails(reader: reader, pull: pull, result: result)
                    if let target {
                        let watching = reader.watching(pull)
                        Button {
                            guard !checkingAlerts, reader.watching(pull) == watching else { return }
                            checkingAlerts = true
                            Task {
                                defer { checkingAlerts = false }
                                if !workspace.notices.enabled && !watching {
                                    await workspace.notices.setEnabled(true)
                                }
                                guard connection == reader.connection, reader.watching(pull) == watching,
                                      watching || workspace.notices.enabled else { return }
                                reader.watch(pull, target: target, notices: workspace.notices)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                AstraIcon(watching ? "bell-off" : "bell", size: 14)
                                Text(checkingAlerts ? "Checking alerts…" : (watching ? "Stop updates" : "Notify me of changes"))
                            }
                        }
                        .disabled(checkingAlerts)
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
            ForEach(AstraStringItem.rows(result.warnings)) { Text($0.text).foregroundStyle(.orange) }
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
                    ForEach(AstraStringItem.rows(values)) { row in
                        Text(row.text).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .help("Show or hide \(label.lowercased())")
            }
        }
    }
}
