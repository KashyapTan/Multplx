import SwiftUI

struct GitHubSettings: View {
    let workspace: Workspace
    @Environment(\.settingsPageActive) private var active
    @Environment(\.scenePhase) private var phase
    private var reader: CompanionGitHubReader { workspace.github }

    var body: some View {
        SettingsPage(.github) {
            CompanionGitHubView(workspace: workspace)
        } actions: {
            AstraRefreshIndicator(refreshing: reader.checkingAccounts || reader.checkingAccess,
                                  label: "Checking GitHub")
            AstraIconButton("Refresh GitHub accounts and access", icon: "refresh") {
                reader.refreshAccounts()
                reader.refreshAccess()
            }
            .disabled(workspace.demo || reader.busy || reader.checkingAccounts)
            .accessibilityIdentifier("github-refresh")
            .settingsTarget("github.refresh")
        }
        .onChange(of: active, initial: true) { _, visible in
            if visible && !workspace.demo { reader.refreshAccounts() }
        }
        .onChange(of: phase) { _, phase in
            if phase == .active && active && !workspace.demo { reader.refreshAccounts() }
        }
    }
}

struct CompanionGitHubView: View {
    let workspace: Workspace
    @Environment(\.openURL) private var openURL
    @Environment(\.settingsPageActive) private var active
    @State private var advanced = false
    @State private var kind: GitHubSite.Kind = .cloud
    @State private var address = ""
    @State private var client = ""
    @State private var reference = ""
    @State private var switching: GitHubCLIAccount?

    private var reader: CompanionGitHubReader { workspace.github }
    private var site: GitHubSite? { try? GitHubSite(kind == .cloud ? kind.rawValue : address, kind: kind) }
    private var registration: GitHubRegistration? {
        guard let site else { return nil }
        return try? GitHubRegistration(site: site, client: client)
    }

    var body: some View {
        AstraScrollView {
            VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
                SettingsGroup("GitHub CLI") {
                    hosts.settingsTarget("github.hosts")
                    if !reader.accounts.isEmpty { Divider() }
                    VStack(alignment: .leading, spacing: 9) {
                        account
                        if let issue = reader.issue, issue != .cliMissing {
                            Text(issue.localizedDescription).foregroundStyle(AstraStyle.text).accessibilityIdentifier("github-issue")
                        }
                    }
                    .frame(minHeight: SettingsLayout.rowHeight)
                    .padding(.vertical, 8)
                    .settingsTarget("github.add")
                }
                GitHubAccessView(reader: reader, select: select)
                SettingsGroup("Pull requests") {
                    pullRequests.padding(.vertical, 14)
                }
                .settingsTarget("github.pulls")
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(SettingsLayout.rowFont)
        .onChange(of: reader.device?.code) { _, _ in
            if active, let device = reader.device { openURL(device.url) }
        }
        .onChange(of: address) { _, _ in
            if !reader.busy && reader.connection == nil && reader.candidate == nil { reader.cancel() }
        }
        .onChange(of: reader.connection) { _, connected in
            if connected != nil { advanced = false }
        }
        .onChange(of: workspace.displayedSessionID) { _, _ in
            reference = ""
            switching = nil
        }
        .astraAlert("Switch GitHub CLI account?", isPresented: Binding(
            get: { switching != nil }, set: { if !$0 { switching = nil } }
        ), presenting: switching) { row in
            Button("Switch account") { reader.connect(row, switchCLI: true) }
            Button("Cancel", role: .cancel) {}
        } message: { row in
            Text("Make @\(row.login) active on \(row.site.host)? This also changes the account used by other GitHub CLI commands on this Mac.")
        }
    }

    private var hosts: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let issue = reader.scanIssue {
                HStack(spacing: 12) {
                    Text(issue.localizedDescription).foregroundStyle(AstraStyle.muted)
                    if reader.cliMissing, let installer = URL(string: "https://cli.github.com/") {
                        Spacer(minLength: 0)
                        Link("Get GitHub CLI", destination: installer)
                            .accessibilityIdentifier("github-install-cli")
                            .help("Open the GitHub CLI installation page")
                    }
                }
                .frame(minHeight: SettingsLayout.rowHeight)
                Divider()
            } else if reader.accounts.isEmpty && !workspace.demo {
                Text(reader.checkingAccounts ? "Checking GitHub CLI…" : "No GitHub CLI accounts detected.")
                    .foregroundStyle(AstraStyle.muted).frame(minHeight: SettingsLayout.rowHeight)
            }
            ForEach(reader.accounts) { row in
                if row.id != reader.accounts.first?.id { Divider() }
                GitHubHostRow(reader: reader, row: row) {
                    if row.state == .success { select(row) }
                    else { manual(row.site) }
                }
                .disabled(workspace.demo || reader.busy || reader.candidate != nil || reader.removal != nil
                          || reader.connection?.account.registration.usesCLI == false)
            }
        }
    }

    private func select(_ row: GitHubCLIAccount) {
        guard !workspace.demo, !reader.busy else { return }
        if row.active { reader.connect(row) }
        else { switching = row }
    }

    private func manual(_ selected: GitHubSite? = nil) {
        advanced = true
        if let selected {
            kind = selected.kind
            address = selected.host
            client = ""
        }
    }

    private func beginSignIn(_ registration: GitHubRegistration, resume: Bool = false) {
        guard !workspace.demo, !reader.busy, !registration.usesCLI || !reader.cliMissing else { return }
        reader.prepareManualSignIn()
        reader.signIn(registration, resume: resume)
    }

    private var pullRequests: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                AstraIcon("git-pull-request").foregroundStyle(AstraStyle.muted)
                TextField("PR URL or owner/repo#123", text: $reference)
                    .astraCompactField()
                    .accessibilityIdentifier("github-pull-reference")
            }
            if !reference.isEmpty {
                if let pull = GitHubPull(reference, site: reader.connection?.account.registration.site ?? site) {
                    Button("Show \(pull.label)") { reader.selected = pull; reference = "" }
                } else {
                    Text("Include the host, owner and repository to identify this PR.").foregroundStyle(AstraStyle.muted)
                }
            }
            if let pull = reader.selected {
                if let head = reader.notified, head.pull == pull, head.account == reader.connection?.account {
                    HStack(spacing: 6) {
                        AstraIcon("bell-dot", size: 14)
                        Text("Notification for \(head.sha)").font(.astra(.caption)).monospacedDigit().textSelection(.enabled)
                    }
                }
                GitHubCard(workspace: workspace, pull: pull, target: nil)
            }
            CompanionGitHubCards(workspace: workspace, agent: workspace.host.snapshot?.main, summary: true)
        }
    }

    @ViewBuilder private var account: some View {
        if let connected = reader.connection {
            let registration = connected.account.registration
            if !registration.usesCLI { identity(connected) }
            HStack(spacing: 12) {
                if registration.usesCLI && !advanced {
                    Button("Add another host") { manual() }
                        .disabled(reader.busy)
                        .accessibilityIdentifier("github-advanced")
                }
                Spacer(minLength: 0)
                Button("Disconnect", role: .destructive) {
                    if reader.connection == connected { reader.disconnect() }
                }.disabled(reader.connecting != nil)
                AstraInfoButton("Review GitHub access") {
                    identity(connected)
                    if registration.usesCLI {
                        Text("Disconnect leaves GitHub CLI signed in. Revoking on GitHub affects other CLI sessions.")
                    }
                    Link("Review or revoke on GitHub", destination: registration.site.origin
                        .appending(path: registration.usesCLI ? "settings/applications" : "settings/apps/authorizations"))
                }
            }
            if registration.usesCLI && advanced {
                signIn.disabled(reader.busy)
            }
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
                Text(device.code).font(.astra(.title2)).monospacedDigit().textSelection(.enabled)
                Button("Open GitHub sign-in") { openURL(device.url) }
                Text("Waiting for authorization…")
            } else {
                ProgressView("Checking GitHub…").controlSize(.small)
            }
            Button("Cancel") { reader.cancel() }.disabled(reader.connecting?.active == false)
        } else if !reader.accounts.isEmpty && !advanced && reader.issue != .cliLogin && reader.issue != .cliFailed {
            HStack {
                Button("Add another host") { manual() }
                    .accessibilityIdentifier("github-advanced")
                Text("Connect to list repositories. Only selected repositories can be read.")
                    .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
            }
        } else {
            signIn
        }
    }

    @ViewBuilder private var signIn: some View {
        let standard = site.map(reader.standard)
        let choice = advanced && !client.isEmpty ? registration : standard
        if !reader.cliMissing || choice?.usesCLI == false {
            Button("Sign in with GitHub") {
                if let choice { beginSignIn(choice) }
            }.accessibilityIdentifier("github-sign-in").disabled(choice == nil || workspace.demo)
        }
        if let choice, choice.usesCLI, !reader.cliMissing {
            Text("Check GitHub CLI for an existing account on \(choice.site.host) without copying credentials.")
        } else if let choice, !choice.usesCLI {
            if let account = reader.saved(choice) {
                Button("Reconnect saved account \(String(account.id))") { beginSignIn(choice, resume: true) }
                    .disabled(workspace.demo)
            }
            if !reader.cliMissing {
                Button("Use existing GitHub CLI account") { beginSignIn(.init(cli: choice.site)) }
                    .disabled(workspace.demo)
            }
        }
        Text("Read-only pull requests, checks, commit statuses and metadata. PR links work without signing in.")
            .foregroundStyle(AstraStyle.muted)
        if !reader.cliMissing, let site, reader.issue == .cliLogin || reader.issue == .cliFailed {
            Text("Signing in changes the active GitHub CLI account on \(site.host). GitHub CLI requests its standard repository, organization and gist permissions, including write access. Multplx only reads data.")
            Text("GitHub CLI saves the login and may use a plain text file if secure storage is unavailable.")
                .font(.astra(.caption)).foregroundStyle(AstraStyle.muted)
            Button("Continue in browser") { reader.signIn(.init(cli: site), login: true) }
                .disabled(workspace.demo).accessibilityIdentifier("github-cli-login")
        }
        Button {
            advanced.toggle()
            if !advanced { kind = .cloud; client = ""; address = "" }
        } label: {
            HStack {
                AstraIcon(advanced ? "chevron-down" : "chevron-right", size: 14)
                Text(advanced ? "Hide advanced options" : reader.cliMissing && standard?.usesCLI == true ? "Use a GitHub App" : "Add another host")
            }
        }
        .accessibilityIdentifier("github-advanced")
        .accessibilityValue(advanced ? "Expanded" : "Collapsed")
        if advanced {
            if reader.cliMissing && standard?.usesCLI != false {
                Text("Enter the public client ID of an approved GitHub App.")
                    .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
            }
            HStack {
                Text("Host")
                AstraPicker("Host", selection: Binding(get: { kind }, set: { kind = $0; address = ""; client = "" }),
                            options: GitHubSite.Kind.allCases.map { AstraChoice($0, $0.rawValue) })
                    .accessibilityIdentifier("github-host")
            }
            if kind != .cloud {
                TextField(kind == .regional ? "tenant.ghe.com" : "Enterprise Server HTTPS host", text: $address)
                    .astraCompactField()
                Text("Start your organization’s SSO session before authorizing GitHub.").font(.astra(.caption))
            }
            HStack(spacing: 6) {
                TextField("Read-only app client ID", text: $client)
                    .astraCompactField()
                    .accessibilityIdentifier("github-client-id")
                AstraInfoButton("GitHub App requirements") {
                    Text("Use your organization’s approved GitHub App with device authorization enabled.")
                    Text("Install it on selected repositories only.")
                }
                .accessibilityIdentifier("github-client-help")
            }
            if let site {
                Text("Sign in at \(site.origin.absoluteString)\nRead from \(site.api.absoluteString)")
                    .font(.astra(.caption)).textSelection(.enabled)
                if !client.isEmpty && registration == nil {
                    Text("Enter a valid public client ID. Never paste a token or secret.").foregroundStyle(AstraStyle.text)
                }
            } else {
                Text("Enter the exact HTTPS host without a path.").foregroundStyle(AstraStyle.muted)
            }
        }
    }

    private func identity(_ connection: CompanionGitHubReader.Connection) -> some View {
        VStack(alignment: .leading) {
            Text("@\(connection.identity.user.login) · \(connection.account.registration.site.host)").bold()
            HStack {
                Text(connection.identity.app)
                if let appID = connection.identity.appID {
                    Text("App \(String(appID))").foregroundStyle(AstraStyle.muted)
                        .help("Client \(connection.account.registration.client)")
                } else if let executable = reader.cliExecutable {
                    WorkspacePathButton(path: executable.path, actionLabel: "Copy GitHub CLI path", showsReviewButton: true)
                }
            }
        }.textSelection(.enabled)
    }
}

private struct GitHubHostRow: View {
    let reader: CompanionGitHubReader
    let row: GitHubCLIAccount
    let choose: () -> Void

    private var status: String {
        if reader.connecting == row { return "Checking…" }
        if reader.accountIssues[row.id] != nil { return "Check failed" }
        switch row.state {
        case .timeout: return "Unreachable"
        case .expired: return "Expired"
        case .error: return "Sign-in needed"
        case .success:
            if !row.active { return "Inactive" }
            return reader.connectedAccount(for: row) == nil ? "Active in CLI" : "Connected"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            AstraIcon("git-branch", size: 16)
                .frame(width: 30, height: 30)
                .background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 3) {
                Text(row.site.host).textSelection(.enabled)
                HStack(spacing: 6) {
                    if !row.login.isEmpty { Text("@\(row.login)") }
                    if row.site.kind != .cloud {
                        Text(row.site.kind == .regional ? "Enterprise Cloud" : "Enterprise Server")
                            .font(.astra(size: 12, weight: .medium))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 4))
                    }
                }
                .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
                if let issue = reader.accountIssues[row.id] {
                    Text(issue.localizedDescription).font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.text)
                } else if row.state == .timeout {
                    Text("Check your network or VPN and refresh.").font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
                }
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 6) {
                    Circle().frame(width: 5, height: 5).accessibilityHidden(true)
                    Text(status)
                }.foregroundStyle(AstraStyle.muted).font(SettingsLayout.secondaryFont)
                let saved = reader.connectedAccount(for: row)
                if row.state != .timeout && (saved == nil || saved != reader.connection) {
                    let action = saved == nil ? "Connect" : "Use"
                    Button(row.state != .success ? "Check sign-in" : row.active ? action : "Switch…", action: choose)
                        .accessibilityIdentifier("github-connect-" + row.id)
                        .accessibilityHint(row.label)
                }
            }
        }
        .padding(.vertical, 8).frame(minHeight: SettingsLayout.rowHeight)
    }
}

private struct GitHubAccessView: View {
    let reader: CompanionGitHubReader
    let select: (GitHubCLIAccount) -> Void
    @State private var filters: [GitHubAccount: String] = [:]

    var body: some View {
        SettingsGroup("Repositories") {
            HStack {
                Text("Account")
                Spacer()
                if let connection = reader.connection {
                    let site = connection.account.registration.site
                    let label = "@\(connection.identity.user.login) · \(site.host)"
                    if connection.account.registration.usesCLI {
                        AstraMenu("Repository account", value: label, items: reader.accounts.map { row in
                            let current = reader.connectedAccount(for: row) == connection
                            return AstraMenuItem(row.label + (row.active ? "" : " · Switch…"), selected: current,
                                                 enabled: row.state == .success && !current,
                                                 id: "github-account-" + row.id) {
                                guard reader.connection == connection, reader.accounts.contains(row) else { return }
                                select(row)
                            }
                        })
                        .frame(maxWidth: 300, alignment: .trailing)
                        .disabled(reader.busy || reader.cliMissing)
                        .accessibilityIdentifier("github-account")
                    } else {
                        Text(label).foregroundStyle(AstraStyle.muted)
                    }
                } else {
                    Text("Connect an account above.").foregroundStyle(AstraStyle.muted)
                }
            }
            .frame(minHeight: SettingsLayout.rowHeight)
            .settingsTarget("github.account")
            VStack(alignment: .leading, spacing: 0) {
                if let connection = reader.connection {
                    Divider()
                    if let access = reader.access {
                        repositories(access, for: connection)
                    } else {
                        HStack {
                            if reader.checkingAccess {
                                Text("Finding repositories…").foregroundStyle(AstraStyle.muted)
                            } else {
                                Button("Refresh access") { reader.refreshAccess() }.disabled(reader.busy)
                            }
                        }.frame(minHeight: SettingsLayout.rowHeight)
                    }
                }
            }.settingsTarget("github.repositories")
        }
    }

    @ViewBuilder private func repositories(_ access: GitHubAccess, for connection: CompanionGitHubReader.Connection) -> some View {
        let account = connection.account
        let filter = filters[account, default: ""]
        let matches = access.repositories.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) }
        if access.repositories.count > 8 || !filter.isEmpty {
            TextField("Filter repositories", text: Binding(
                get: { filters[account, default: ""] }, set: { filters[account] = $0 }
            )).astraCompactField().frame(minHeight: SettingsLayout.rowHeight)
            Divider()
        }
        ForEach(AstraStringItem.rows(access.warnings)) { Text($0.text).foregroundStyle(AstraStyle.text).padding(.vertical, 8) }
        if matches.isEmpty {
            Text(access.repositories.isEmpty ? "No repositories found. Check repository permissions and organization SSO."
                 : "No matching repositories.").foregroundStyle(AstraStyle.muted).frame(minHeight: SettingsLayout.rowHeight)
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(matches, id: \.self) { repository in
                    if repository != matches.first { Divider() }
                    HStack(spacing: 12) {
                        Image(systemName: "book.closed").foregroundStyle(AstraStyle.muted).accessibilityHidden(true)
                        Text(repository.name).textSelection(.enabled)
                        Spacer(minLength: 0)
                        if !account.registration.usesCLI || reader.allowed.contains(repository) {
                            AstraIconButton("Show pull requests for \(repository.name)", icon: "git-pull-request") {
                                if reader.connection == connection { reader.discover(repository) }
                            }
                        }
                        if account.registration.usesCLI {
                            Toggle(repository.name, isOn: Binding(
                                get: { reader.connection == connection && reader.allowed.contains(repository) },
                                set: { if reader.connection == connection { reader.allow(repository, enabled: $0) } }
                            )).labelsHidden().toggleStyle(.switch).astraControlHover().controlSize(.small)
                                .accessibilityIdentifier("github-repository-" + repository.name)
                        }
                    }.disabled(reader.busy).frame(minHeight: SettingsLayout.rowHeight)
                }
            }
        }
        if !access.organizations.isEmpty {
            Divider()
            DisclosureGroup("Organizations (\(access.organizations.count))") {
                ForEach(access.organizations, id: \.self) { Text($0) }
            }.padding(.vertical, 12)
        }
        if let list = reader.discovery, list.account == account {
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("Open pull requests · \(list.repository.name)").font(.astra(.headline))
                if list.items.isEmpty { Text("No open pull requests.") }
                ForEach(list.items) { item in
                    Button("#\(item.id.number) \(item.title)") {
                        if reader.connection == connection { reader.selected = item.id }
                    }.astraButtonStyle(.link)
                }
                if list.more { Text("First \(list.items.count) shown.").font(.astra(.caption)) }
            }.padding(.vertical, 12)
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
        guard let agent, let snapshot = workspace.host.snapshot else { return [] }
        let site = try? GitHubSite("github.com")
        let session = summary || agent.target.taskID == "main"
        // An explicit empty index is authoritative. The individual chat can
        // also show a link most recently cited by another member, but only if
        // the host recognized that same reference in this session.
        if snapshot.sessionPullRequestRevision != nil || !snapshot.sessionPullRequests.isEmpty {
            guard let scope = GitPullRequestScope(workspace),
                  snapshot.agents.contains(where: { $0.target == agent.target }) else { return [] }
            let links = scope.references(in: workspace)
            if !session {
                guard !links.isEmpty else { return [] }
                let mentioned = Set(GitWidgetMentions.links(agent: agent, evidence: snapshot.evidence, site: site))
                return links.compactMap { ref in
                    guard ref.conversationID == agent.id || mentioned.contains(ref.pull) else { return nil }
                    return Item(id: ref.pull, target: agent.target)
                }
            }
            let targets = Dictionary(uniqueKeysWithValues: snapshot.agents.map { ($0.id, $0.target) })
            return links.compactMap { ref in
                targets[ref.conversationID].map { Item(id: ref.pull, target: $0) }
            }
        }
        // Legacy hosts only expose the loaded conversation.
        let confirmed = GitPullRequestScope.confirmedSites(workspace.github)
        var seen = Set<GitHubPull>()
        return (session ? [agent] + snapshot.agents.filter { $0.id != agent.id } : [agent]).flatMap { chat in
            GitWidgetMentions.links(agent: chat, evidence: snapshot.evidence, site: site).compactMap { pull in
                guard GitPullRequestScope.isGitHub(pull.site, confirmed: confirmed),
                      seen.insert(pull).inserted else { return nil }
                return Item(id: pull, target: chat.target)
            }
        }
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
            .astraButtonStyle(.link)
            .help("Enter owner/repo#number to identify this pull request")
        }
    }
}

private struct GitHubAlertNotice: View {
    @ObservedObject var notices: Notices

    var body: some View {
        if !notices.enabled {
            Text(notices.issue ?? "Also enables workspace alerts for questions and pull requests. Alerts include task titles.")
                .font(.astra(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct GitHubCard: View {
    let workspace: Workspace
    let pull: GitHubPull
    let target: NativeTarget?
    @Environment(\.scenePhase) private var phase
    @Environment(\.settingsPageActive) private var active
    @State private var checkingAlerts = false
    private var reader: CompanionGitHubReader { workspace.github }

    var body: some View {
        let session = workspace.displayedSessionID
        VStack(alignment: .leading, spacing: 7) {
            header
            if let connection = reader.connection, connection.account.registration.site == pull.site {
                Text("Reading as @\(connection.identity.user.login)").font(.astra(.caption)).foregroundStyle(.secondary)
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
                                guard session == workspace.displayedSessionID, connection == reader.connection,
                                      reader.watching(pull) == watching,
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
                            Text("Checks for changes while visible.").font(.astra(.caption)).foregroundStyle(.secondary)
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
        .task(id: active && phase == .active && reader.watching(pull)) {
            while !Task.isCancelled && active && phase == .active && reader.watching(pull) {
                do { try await Task.sleep(for: .seconds(90)) } catch { return }
                if let current = reader.snapshot(pull), current.observed.timeIntervalSinceNow < -80,
                   session == workspace.displayedSessionID, phase == .active, reader.watching(pull),
                   !Task.isCancelled { reader.refresh(pull) }
            }
        }
    }

    private var header: some View {
        let session = workspace.displayedSessionID
        return HStack(spacing: 8) {
            Text(pull.label).font(.astra(.callout, weight: .semibold)).textSelection(.enabled)
            Spacer(minLength: 0)
            Link(destination: pull.url) {
                AstraIcon("open-external", size: 15)
                    .frame(width: 26, height: 26).contentShape(Rectangle())
            }
            .accessibilityLabel("Open \(pull.label) on GitHub")
            .help("Open \(pull.label) on GitHub")
            .accessibilityIdentifier("github-open-pr")
            if let connection = reader.connection, connection.account.registration.site == pull.site {
                Button {
                    if session == workspace.displayedSessionID && reader.connection == connection { reader.refresh(pull) }
                } label: {
                    ZStack {
                        AstraIcon("refresh", size: 15).opacity(reader.refreshing == pull ? 0 : 1)
                        AstraRefreshIndicator(refreshing: reader.refreshing == pull, label: "Refreshing pull request")
                    }
                    .frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .accessibilityLabel(reader.refreshing == pull ? "Refreshing…" : "Refresh")
                .accessibilityValue(pull.label)
                .help("Refresh \(pull.label)")
                .disabled(reader.busy).accessibilityIdentifier("github-refresh-pull")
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
            Text(result.title).font(.astra(.headline))
            Text("\(result.state) · \(result.source) → \(result.destination)")
            HStack(spacing: 4) {
                Text("Observed head \(result.key.sha.prefix(10))").font(.astra(.caption)).monospacedDigit().help(result.key.sha)
                AstraInfoButton("Pull request details") {
                    Text(result.key.sha).font(.astra(.callout)).monospacedDigit()
                    Text("Updated \(result.updated)")
                }
                .accessibilityIdentifier("github-head-details")
            }
            TimelineView(.periodic(from: result.observed, by: 60)) { timeline in
                let stale = reader.stale.contains(pull) || timeline.date.timeIntervalSince(result.observed) > 180
                Text("\(stale ? "Stale · " : "")Checked \(result.observed.formatted())")
                    .font(.astra(.caption)).foregroundStyle(stale ? Color.orange : Color.secondary)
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
