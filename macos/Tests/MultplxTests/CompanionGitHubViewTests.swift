import SwiftUI
import Testing
import UserNotifications
@testable import Multplx

/// Exercise the actual reader, REST decoding and device flow, with no live credential store or network.
actor PanelPeer: GitHubTransport, GitHubVault {
    var requests: [URLRequest] = []
    private var tokens: [GitHubAccount: GitHubTokens] = [:]
    private var status = 200
    private var checks = "skipped"
    private var accountID = 17
    private var cannotRemove = false
    let sha = String(repeating: "b", count: 40)

    func configure(status: Int = 200, checks: String = "skipped", accountID: Int = 17, cannotRemove: Bool = false) {
        self.status = status
        self.checks = checks
        self.accountID = accountID
        self.cannotRemove = cannotRemove
    }

    func send(_ request: URLRequest) throws -> GitHubResponse {
        requests.append(request)
        guard let url = request.url else { throw GitHubError.invalid }
        func json(_ text: String, _ code: Int = 200) -> GitHubResponse {
            GitHubResponse(code: code, payload: Data(text.utf8))
        }
        if status != 200 { return json("", status) }
        switch url.path {
        case "/login/device/code":
            return json(#"{"user_code":"ABCD-EF12","device_code":"test","verification_uri":"https://github.com/login/device","expires_in":900,"interval":60}"#)
        case "/user":
            return json(#"{"id":\#(accountID),"login":"sample\#(accountID)"}"#)
        case "/user/installations":
            return json("""
                {"installations":[{"id":87,"app_id":12,"app_slug":"reader","repository_selection":"selected",
                "account":{"login":"org","id":23},"permissions":{"metadata":"read",
                "pull_requests":"read","checks":"read","statuses":"read"}}]}
                """)
        case "/user/installations/87/repositories":
            return json(#"{"repositories":[{"full_name":"org/demo"}]}"#)
        case "/repos/org/demo/pulls":
            return json(#"[{"number":8,"state":"open","base":{"repo":{"full_name":"org/demo"}},"title":"List preview"}]"#)
        case "/repos/org/demo/pulls/8":
            return json("""
                {"number":8,"title":"Report for account \(accountID)","state":"open","draft":true,"merged":false,
                 "base":{"ref":"main","sha":"\(sha)","repo":{"full_name":"org/demo"}},
                 "head":{"ref":"feature","sha":"\(sha)","repo":null},"updated_at":"2026-01-02T00:01:02Z"}
                """)
        case "/repos/org/demo/commits/\(sha)/check-runs":
            return json(#"{"check_runs":[{"name":"CI","head_sha":"\#(sha)","status":"completed","conclusion":"\#(checks)"}]}"#)
        case "/repos/org/demo/commits/\(sha)/status":
            return json(#"{"sha":"\#(sha)","statuses":[{"context":"build","state":"pending"}]}"#)
        case "/repos/org/demo/pulls/8/reviews":
            return json(#"[{"user":{"id":18,"login":"reviewer"},"state":"DISMISSED","commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]"#)
        default:
            throw GitHubError.invalid
        }
    }

    func replace(_ pair: GitHubTokens, for account: GitHubAccount) { tokens[account] = pair }
    func load(_ account: GitHubAccount) throws -> GitHubTokens {
        guard let value = tokens[account] else { throw GitHubError.signIn }
        return value
    }
    func remove(_ account: GitHubAccount) throws {
        if cannotRemove { throw GitHubError.keychain }
        tokens[account] = nil
    }
}

@MainActor
struct PanelFixture {
    let suite = "GitHubPanel." + UUID().uuidString
    let peer = PanelPeer()
    let defaults: UserDefaults
    let workspace: Workspace
    let registration: GitHubRegistration
    let pull: GitHubPull
    var reader: CompanionGitHubReader { workspace.github }

    init(demo: Bool = true, host: String = "github.com", message: String = "", bundled: Bool = false) async throws {
        let app = try GitHubRegistration(site: GitHubSite(host), client: "Iv1.fixture")
        registration = app
        pull = try #require(GitHubPull("org/demo#8", site: app.site))
        let isolated = try #require(UserDefaults(suiteName: suite))
        defaults = isolated
        var main = ChatFixture.agent()
        main.messages = [NativeMessage(id: "m", role: "assistant", text: message, status: "completed")]
        let home = FileManager.default.temporaryDirectory.appending(path: suite)
        let store = NativeHostStore(home: home, transport: ChatPeer(ChatFixture.projection([main])))
        let github = CompanionGitHubReader(vault: peer, transport: peer, defaults: isolated,
                                            bundledClient: bundled ? app.client : nil,
                                            cli: { _ in throw GitHubError.cliMissing })
        workspace = Workspace(demo: demo, host: store, github: github)
        await store.refresh()
        try #require(store.snapshot?.main?.target == main.target)
    }

    func close() {
        reader.cancel()
        defaults.removePersistentDomain(forName: suite)
    }

    func restore(id: UInt64 = 17, confirm: Bool = true) async throws {
        let account = GitHubAccount(registration: registration, id: id)
        await peer.configure(accountID: Int(id))
        await peer.replace(GitHubTokens(access: "ghu_fixture"), for: account)
        defaults.set(String(id), forKey: "GitHubReader.\(registration.site.host)/\(registration.client)")
        reader.signIn(registration, resume: true)
        await reader.operation?.value
        try #require(reader.candidate?.account == account)
        if confirm {
            reader.confirm()
            await reader.operation?.value
            try #require(reader.connection?.account == account)
        }
    }
}

/// Keep the panel's own button actions, expose enabled state to this window and avoid
/// system accessibility, foreground clicks and external browsing.
private final class PanelAction: NSView {
    var enabled = false
    var invoke: (() -> Void)?
}

private struct PanelActionView: NSViewRepresentable {
    let action: () -> Void
    func makeNSView(context: Context) -> PanelAction { PanelAction() }
    func updateNSView(_ control: PanelAction, context: Context) {
        control.enabled = context.environment.isEnabled
        control.invoke = action
    }
}

private struct PanelButtons: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background(PanelActionView { configuration.trigger() })
    }
}

private struct ExpandedGroups: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading) {
            configuration.label
            configuration.content.disclosureGroupStyle(ExpandedRows())
        }
    }
}

private struct ExpandedRows: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading) {
            configuration.label
            configuration.content
        }
    }
}

@MainActor
private func mountGitHub(_ content: some View) -> HostedView<some View> {
    HostedView(content.buttonStyle(PanelButtons()).textSelection(.enabled)
        .disclosureGroupStyle(ExpandedGroups()).environment(\.openURL, OpenURLAction { _ in .discarded }),
        width: 1080, height: 760)
}

private extension HostedView {
    var actions: [PanelAction] {
        views(PanelAction.self).sorted {
            let a = $0.convert($0.bounds, to: host), b = $1.convert($1.bounds, to: host)
            return a.minY == b.minY ? a.minX < b.minX : a.minY < b.minY
        }
    }

    func includes(_ text: String) -> Bool {
        displayedText(matching: { $0.contains(text) }) != nil
    }

    func see(_ text: String) async throws {
        try await wait(for: text) { includes(text) }
    }

    func enter(_ text: String, in placeholder: String) async throws {
        func find() -> NSTextField? { views(NSTextField.self).first { $0.placeholderString == placeholder } }
        try await wait(for: placeholder) { find() != nil }
        let field = try #require(find())
        field.stringValue = text
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    }
}

@MainActor @Suite(.serialized)
struct CompanionGitHubViewTests {
    @Test func sessionSwitchDropsLatePullResultsWithoutDroppingAccount() async throws {
        let fixture = try await PanelFixture()
        defer { fixture.close() }
        try await fixture.restore()
        let reader = fixture.reader
        let account = try #require(reader.connection)
        fixture.workspace.displayedSessionID = "previous"
        reader.selected = fixture.pull
        reader.refresh(fixture.pull)
        let read = try #require(reader.operation)
        fixture.workspace.displayedSessionID = "next"
        await read.value
        #expect(reader.selected == nil && reader.snapshot(fixture.pull) == nil && reader.connection == account)
        await fixture.peer.configure(status: 503)
        reader.refresh(fixture.pull)
        fixture.workspace.displayedSessionID = "last"
        await reader.operation?.value
        #expect(reader.issue == nil && reader.connection == account)
        await fixture.peer.configure(status: 401)
        reader.refresh(fixture.pull)
        fixture.workspace.displayedSessionID = "current"
        await reader.operation?.value
        #expect(reader.issue == .signIn && reader.connection == nil)
    }

    @Test func invalidClientAndDemoCannotStartAuthorization() async throws {
        let fixture = try await PanelFixture()
        let view = mountGitHub(CompanionGitHubView(workspace: fixture.workspace))
        defer { view.close(); fixture.close() }
        try await view.see("PR links work without signing in")
        #expect(view.actions.first?.enabled == false)
        #expect(!view.includes("Read from https://api.github.com"))
        view.actions.last?.invoke?()
        try await view.enter("bad", in: "Read-only app client ID")
        try await view.see("Enter a valid public client ID")
        try await view.enter(fixture.registration.client, in: "Read-only app client ID")
        try await view.wait(for: "valid client in demo") { !view.includes("Enter a valid public client ID") }
        #expect(view.actions.first?.enabled == false)
        #expect(await fixture.peer.requests.isEmpty)
    }

    @Test func standardButtonNeedsNoRegistrationAndOffersCLIRetry() async throws {
        let fixture = try await PanelFixture(demo: false)
        let view = mountGitHub(CompanionGitHubView(workspace: fixture.workspace))
        defer { view.close(); fixture.close() }
        try await view.see("Check GitHub CLI for an existing account")
        #expect(view.actions.first?.enabled == true)
        #expect(!view.includes("Read from https://api.github.com"))
        view.actions.first?.invoke?()
        try await view.see("Install GitHub CLI")
        #expect(!view.includes("Check GitHub CLI for an existing account"))
        #expect(await fixture.peer.requests.isEmpty)
    }

    @Test func initialMissingCLIScanStillOffersManualAppRegistration() async throws {
        let fixture = try await PanelFixture(demo: false)
        fixture.reader.refreshAccounts()
        await fixture.reader.accountScan?.value
        let view = mountGitHub(CompanionGitHubView(workspace: fixture.workspace))
        defer { view.close(); fixture.close() }
        try await view.see("Install GitHub CLI")
        #expect(!view.includes("Check GitHub CLI for an existing account"))
        view.actions.last?.invoke?()
        try await view.see("Enter the public client ID")
        try await view.enter(fixture.registration.client, in: "Read-only app client ID")
        try await view.see("Read from https://api.github.com")
        #expect(fixture.reader.device == nil && fixture.reader.connection == nil)
        #expect(await fixture.peer.requests.isEmpty)
    }

    @Test func approvedOriginShowsOnlyItsOwnCodeAndCancellationStopsAuthorization() async throws {
        let fixture = try await PanelFixture(demo: false, bundled: true)
        let view = mountGitHub(CompanionGitHubView(workspace: fixture.workspace))
        defer { view.close(); fixture.close() }
        try await view.see("PR links work without signing in")
        try await view.wait(for: "enabled sign-in") { view.actions.first?.enabled == true }
        view.actions.first?.invoke?()
        try await view.see("ABCD-EF12")
        try await view.see("Enter this code only on github.com")
        let login = fixture.reader.operation
        view.actions.last?.invoke?()
        try await view.see("PR links work without signing in")
        await login?.value
        #expect(fixture.reader.device == nil && fixture.reader.connection == nil)
        #expect(await fixture.peer.requests.map(\.url?.absoluteString) == ["https://github.com/login/device/code"])
    }

    @Test func bareNumberRequiresRepositoryAndDisconnectedReferenceOpensACardOnly() async throws {
        let fixture = try await PanelFixture()
        let view = mountGitHub(CompanionGitHubView(workspace: fixture.workspace))
        defer { view.close(); fixture.close() }
        try await view.enter("#8", in: "PR URL or owner/repo#123")
        let input = try #require(view.views(NSTextField.self).first { $0.placeholderString == "PR URL or owner/repo#123" })
        #expect(input.font?.familyName == "Montserrat")
        try await view.see("Include the host, owner and repository")
        try await view.enter("org/demo#8", in: "PR URL or owner/repo#123")
        try await view.wait(for: "show PR action") { view.actions.count == 3 && view.actions.last?.enabled == true }
        view.actions.last?.invoke?()
        try await view.see("Connect the matching GitHub host")
        #expect(fixture.reader.selected == fixture.pull)
        #expect(await fixture.peer.requests.isEmpty)
    }

    @Test func chatDeduplicatesLinksAndRequestsContextForAnAmbiguousNumber() async throws {
        let fixture = try await PanelFixture(message: "Review PR #8")
        let workspace = fixture.workspace
        var agent = try #require(workspace.host.snapshot?.main)
        let chat = mountGitHub(CompanionGitHubCards(workspace: workspace, agent: agent))
        defer { chat.close(); fixture.close() }
        try await chat.wait(for: "repository prompt") { chat.host.fittingSize.width > 0 }
        try chat.click(CGPoint(x: chat.host.bounds.midX, y: chat.host.bounds.midY))
        try await chat.wait(for: "repository selection") { workspace.sheet?.id == WorkspaceSheet.githubSetup.id }
        #expect(workspace.sheet?.isNativeSheet == false)
        #expect(fixture.reader.selected == nil)

        agent.messages = [NativeMessage(id: "1", role: "assistant", text: "org/demo#8 and \(fixture.pull.url)", status: "completed")]
        let cards = mountGitHub(CompanionGitHubCards(workspace: workspace, agent: agent))
        defer { cards.close() }
        try await cards.see("Pull requests (1)")
        try await cards.see(fixture.pull.label)
        cards.actions.last?.invoke?()
        #expect(fixture.reader.selected == fixture.pull)
        #expect(await fixture.peer.requests.isEmpty)
    }

    @Test func approvedTenantShowsOnlyMatchingPRAndFailedRemovalRemainsRecoverable() async throws {
        let fixture = try await PanelFixture(host: "lab.ghe.com")
        try await fixture.restore(confirm: false)
        let reader = fixture.reader
        let view = mountGitHub(CompanionGitHubView(workspace: fixture.workspace))
        defer { view.close(); fixture.close() }
        try await view.see("Confirm this account")
        try await view.see("@sample17 · lab.ghe.com")
        view.actions.first?.invoke?()
        try await view.wait(for: "confirmed reader") { reader.connection != nil && !reader.busy }
        reader.selected = GitHubPull("https://github.com/org/demo/pull/8")
        try await view.see("Connect the matching GitHub host")
        #expect(!view.includes("Reading as"))
        reader.selected = fixture.pull
        try await view.see("Reading as @sample17")
        view.actions.last?.invoke?()
        try await view.see("Report for account 17")
        #expect(await fixture.peer.requests.allSatisfy { $0.url?.host == "api.lab.ghe.com" })

        await fixture.peer.configure(cannotRemove: true)
        view.actions.first?.invoke?()
        try await view.see("Local credentials still need removal")
        try await view.see("Couldn’t access the private Keychain")
        #expect(reader.connection == nil && reader.snapshot(fixture.pull) == nil)
        #expect(!view.includes("Report for account 17"))
        await fixture.peer.configure()
        view.actions.first?.invoke?()
        try await view.see("PR links work without signing in")
        #expect(reader.removal == nil && reader.saved(fixture.registration) == nil)
    }

    @Test func chatShowsHeadSpecificResultsAndRoutesAChangedCheckOnce() async throws {
        let fixture = try await PanelFixture(message: "org/demo#8")
        try await fixture.restore()
        let workspace = fixture.workspace
        let reader = fixture.reader
        let main = try #require(workspace.host.snapshot?.main)
        let chat = mountGitHub(CompanionGitHubCards(workspace: workspace, agent: main))
        defer { chat.close(); fixture.close() }
        try await chat.see("Reading as @sample17")
        chat.actions.last?.invoke?()
        try await chat.see("Observed head bbbbbbbbbb")
        try await chat.see("Draft · feature → main")
        try await chat.see("Source repository unavailable")
        try await chat.see("CI · skipped")
        try await chat.see("build · pending")
        try await chat.see("DISMISSED · aaaaaaaaaa · older commit")

        var routes: [String] = []
        let notices = Notices(defaults: fixture.defaults, delivery: .init(available: true, authorize: { true }, add: {
            if let route = $0.content.userInfo["task"] as? String { routes.append(route) }
        }, remove: { _ in }))
        await notices.setEnabled(true)
        reader.watch(fixture.pull, target: main.target, notices: notices)
        try await chat.see("Checks for changes while visible")
        await fixture.peer.configure(checks: "success")
        reader.refresh(fixture.pull)
        try await chat.see("CI · success")
        try await chat.wait(for: "single change notification") { routes.count == 1 }
        reader.refresh(fixture.pull)
        await reader.operation?.value
        #expect(routes.count == 1)
        workspace.openNotice(task: routes.first)
        #expect(workspace.tab == .chat)
        #expect(workspace.sheet?.id == WorkspaceSheet.githubSetup.id && workspace.sheet?.isNativeSheet == false)
        #expect(reader.notified == reader.snapshot(fixture.pull)?.key)
        let panel = mountGitHub(CompanionGitHubView(workspace: workspace))
        defer { panel.close() }
        try await panel.see("Notification for bbbbbbbbbb")
        #expect(!panel.includes("Pull requests (1)"))
        reader.watch(fixture.pull, target: main.target, notices: notices)
        #expect(!reader.watching(fixture.pull))
    }

    @Test func offlineDetailsBecomeStaleAndRevocationPurgesThePreviousAccount() async throws {
        let fixture = try await PanelFixture()
        try await fixture.restore()
        let reader = fixture.reader
        reader.selected = fixture.pull
        let panel = mountGitHub(CompanionGitHubView(workspace: fixture.workspace))
        defer { panel.close(); fixture.close() }
        reader.refresh(fixture.pull)
        try await panel.see("Report for account 17")
        await fixture.peer.configure(status: 503)
        reader.refresh(fixture.pull)
        try await panel.see("Couldn’t reach GitHub")
        try await panel.see("Stale")
        #expect(panel.includes("Report for account 17"))
        await fixture.peer.configure(status: 401)
        reader.refresh(fixture.pull)
        try await panel.see("Authorization expired or changed")
        #expect(!panel.includes("Report for account 17"))
        try await fixture.restore(id: 19)
        try await panel.see("Reading as @sample19")
        #expect(reader.snapshot(fixture.pull) == nil)
        #expect(!panel.includes("sample17"))
        reader.refresh(fixture.pull)
        try await panel.see("Report for account 19")
        #expect(!panel.includes("Report for account 17"))
    }

    @Test func recoveryErrorsHaveDistinctLocalExplanations() {
        let failures: [GitHubError] = [.configuration, .device, .expired, .denied, .signIn, .keychain,
            .server, .missing, .sso, .privileges, .installation, .invalid, .offline, .moved,
            .rate(Date(timeIntervalSince1970: 1_800_000_000))]
        let messages = failures.compactMap(\.errorDescription)
        #expect(Set(messages).count == failures.count)
        #expect(GitHubError.sso.localizedDescription.contains("SAML"))
        #expect(GitHubError.privileges.localizedDescription.contains("read-only"))
        #expect(GitHubError.device.localizedDescription.contains("administrator"))
    }
}
