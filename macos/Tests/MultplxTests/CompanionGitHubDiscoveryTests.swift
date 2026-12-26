import Foundation
import Testing
@testable import Multplx

/// A disposable executable exercises the same typed command boundary as the
/// release reader. It accepts only these flags and never uses a network or vault.
@MainActor
private struct DiscoveryFixture {
    let home: URL
    let reader: CompanionGitHubReader

    init() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        home = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let executable = directory.appending(path: "gh")
        let script = #"""
        #!/bin/sh
        case "$*" in
          'auth status --help')
            if [ -f "$HOME/legacy" ]; then echo '--hostname'
            elif [ -f "$HOME/older" ]; then echo '--json hosts'
            else echo '--no-refresh --json hosts'; fi
            exit 0 ;;
          'auth status')
            [ -f "$HOME/legacy" ] || exit 5
            echo '  ✓ Logged in to github.com as first (keyring)' >&2
            echo '  ✓ Logged in to git.example.test account dev (keyring)' >&2
            echo '  - Active account: true' >&2
            echo '  X Failed to log in to team.ghe.com account stale (keyring)' >&2
            echo '  - Active account: false' >&2
            exit 1 ;;
          'auth status --no-refresh --json hosts'|'auth status --json hosts')
            if [ -f "$HOME/older" ]; then [ "$3" = '--json' ] || exit 5
            else [ "$3" = '--no-refresh' ] || exit 5; fi
            if [ -f "$HOME/switch" ]; then first=false; second=true; else first=true; second=false; fi
            if [ -f "$HOME/expired" ]; then state=error; else state=success; fi
            printf '{"hosts":{"github.com":[{"active":%s,"login":"first","state":"success"},{"active":%s,"login":"second","state":"success"}],"git.example.test":[{"active":true,"login":"dev","state":"%s"}],"team.ghe.com":[{"active":true,"login":"dev_team","state":"success"}]}}' "$first" "$second" "$state"
            exit 0 ;;
          'auth switch --hostname github.com --user second')
            : > "$HOME/switch"
            exit 0 ;;
          'api --hostname '*' --method GET --include '*) ;;
          *) : > "$HOME/unexpected"; exit 5 ;;
        esac
        case "$3" in
          github.com)
            login=first; id=71
            if [ -f "$HOME/switch" ]; then login=second; id=72; fi ;;
          git.example.test)
            login=dev; id=71
            if [ -f "$HOME/denied" ]; then printf 'HTTP/2.0 401 Unauthorized\r\n\r\n{}'; exit 1; fi
            if [ -f "$HOME/mismatch" ]; then login=other; fi ;;
          team.ghe.com) login=dev_team; id=73 ;;
          *) exit 5 ;;
        esac
        if [ "$3" = "git.example.test" ] && [ -f "$HOME/sso" ] && [ "$7" != "user" ]; then
          printf 'HTTP/2.0 403 Forbidden\r\nX-GitHub-SSO: required\r\n\r\n{}'
          exit 1
        fi
        printf 'HTTP/2.0 200 OK\r\nX-GitHub-Enterprise-Version: fixture\r\n\r\n'
        case "$7" in
          user) printf '{"id":%s,"login":"%s"}' "$id" "$login" ;;
          user/orgs\?*) echo '[]' ;;
          user/repos\?*)
            : > "$HOME/listed-$3"
            if [ -f "$HOME/changed" ]; then : > "$HOME/switch"; fi
            printf '[{"full_name":"team/common"},{"full_name":"%s/project"}]' "$login" ;;
          repos/team/common/pulls\?*)
            printf '[{"number":8,"state":"open","title":"%s","base":{"repo":{"full_name":"team/common"}}}]' "$login" ;;
          *) : > "$HOME/unexpected"; exit 5 ;;
        esac
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        reader = CompanionGitHubReader(bundledClient: "Iv1.fixture", cli: { site in
            if FileManager.default.fileExists(atPath: directory.appending(path: "missing").path) {
                throw GitHubError.cliMissing
            }
            return GitHubCLI(site: site, executable: executable, environment: ["HOME": directory.path])
        })
    }

    func mark(_ key: String) throws { try Data().write(to: home.appending(path: key)) }
    func has(_ key: String) -> Bool { FileManager.default.fileExists(atPath: home.appending(path: key).path) }
    func close() {
        #expect(!has("unexpected"))
        try? FileManager.default.removeItem(at: home)
    }

    func scan() async {
        reader.refreshAccounts()
        await reader.accountScan?.value
    }

    func connect(_ login: String) async throws {
        let row = try #require(reader.accounts.first { $0.login == login })
        reader.connect(row)
        await reader.operation?.value
        await reader.accountScan?.value
    }
}

@MainActor
struct CompanionGitHubDiscoveryTests {
    @Test func missingCLIRecoversOnRefreshWithoutStartingLoginOrLosingGrants() async throws {
        let fixture = try DiscoveryFixture()
        defer { fixture.close() }
        let reader = fixture.reader
        let repo = try #require(GitHubRepository("github.com/team/common"))
        try fixture.mark("missing")
        await fixture.scan()
        #expect(reader.cliMissing && reader.accounts.isEmpty && reader.issue == nil)
        #expect(reader.connection == nil && reader.candidate == nil && reader.device == nil)
        #expect(!reader.standard(repo.site).usesCLI)
        try FileManager.default.removeItem(at: fixture.home.appending(path: "missing"))
        await fixture.scan()
        #expect(!reader.cliMissing && reader.accounts.count == 4 && reader.issue == nil)
        try await fixture.connect("first")
        reader.allow(repo, enabled: true)
        try fixture.mark("missing")
        await fixture.scan()
        #expect(reader.cliMissing && reader.accounts.isEmpty)
        #expect(reader.connection?.identity.user.login == "first" && reader.allowed == [repo])
        try FileManager.default.removeItem(at: fixture.home.appending(path: "missing"))
        await fixture.scan()
        #expect(!reader.cliMissing && reader.accounts.count == 4)
        #expect(reader.connection?.identity.user.login == "first" && reader.allowed == [repo])
    }

    @Test func firstSettingsScanCanStartDuringAWidgetRead() async throws {
        let fixture = try DiscoveryFixture()
        defer { fixture.close() }
        let reader = fixture.reader
        let repo = try #require(GitHubRepository("github.com/team/common"))
        reader.signIn(.init(cli: repo.site))
        await reader.operation?.value
        reader.confirm(discoverAccess: true)
        await reader.operation?.value
        #expect(reader.accounts.map(\.login) == ["first"])
        reader.allow(repo, enabled: true)
        reader.discover(repo)
        let read = try #require(reader.operation)
        reader.refreshAccounts()
        let scan = try #require(reader.accountScan)
        reader.refreshAccounts()
        #expect(reader.accountScan == scan)
        await scan.value
        await read.value
        #expect(reader.accounts.count == 4 && reader.accountScan == nil)
        #expect(reader.discovery?.items.first?.title == "first" && reader.issue == nil)
    }

    @Test func widgetAndAccessReadsNeverCancelDiscoveryOrPublishAcrossSessions() async throws {
        let fixture = try DiscoveryFixture()
        defer { fixture.close() }
        let reader = fixture.reader
        await fixture.scan()
        try await fixture.connect("first")
        let repo = try #require(GitHubRepository("github.com/team/common"))
        reader.allow(repo, enabled: true)
        reader.selected = GitHubPull("team/common#8", site: repo.site)
        try fixture.mark("expired")
        reader.refreshAccounts()
        let scan = try #require(reader.accountScan)
        reader.discover(repo)
        let read = try #require(reader.operation)
        reader.sessionChanged()
        #expect(!scan.isCancelled)
        await read.value
        await scan.value
        #expect(reader.discovery == nil && reader.selected == nil)
        #expect(reader.accounts.first(where: { $0.login == "dev" })?.state == .error)
        #expect(reader.connection?.identity.user.login == "first" && reader.allowed == [repo])
        reader.refreshAccounts()
        let accessScan = try #require(reader.accountScan)
        reader.refreshAccess()
        #expect(!accessScan.isCancelled)
        await accessScan.value
        await reader.operation?.value
        #expect(reader.allowed == [repo] && reader.issue == nil)
    }

    @Test func identityTransitionsReplaceOldScansAndDrainPendingRequestsOnCancel() async throws {
        let fixture = try DiscoveryFixture()
        defer { fixture.close() }
        let reader = fixture.reader
        await fixture.scan()
        let inactive = try #require(reader.accounts.first(where: { $0.login == "second" }))
        reader.refreshAccounts()
        let oldScan = try #require(reader.accountScan)
        reader.connect(inactive, switchCLI: true)
        #expect(oldScan.isCancelled && reader.accountScan == nil && reader.checkingAccounts)
        reader.refreshAccounts()
        await reader.operation?.value
        await reader.accountScan?.value
        await oldScan.value
        #expect(reader.connection?.identity.user.login == "second")
        #expect(reader.accounts.first?.login == "second" && reader.accounts.first?.active == true)
        reader.disconnect()
        await reader.operation?.value
        try fixture.mark("expired")
        reader.signIn(.init(cli: inactive.site))
        let oldLogin = try #require(reader.operation)
        reader.refreshAccounts()
        #expect(reader.accountScan == nil && reader.checkingAccounts)
        reader.cancel()
        await reader.accountScan?.value
        await oldLogin.value
        #expect(reader.accounts.first(where: { $0.login == "dev" })?.state == .error)
        #expect(reader.connection == nil && reader.candidate == nil && !reader.busy && !reader.checkingAccounts)
    }

    @Test func revokedConnectionCannotBeRestoredByInFlightWidgetData() async throws {
        let fixture = try DiscoveryFixture()
        defer { fixture.close() }
        let reader = fixture.reader
        await fixture.scan()
        try await fixture.connect("dev")
        let repo = try #require(GitHubRepository("git.example.test/team/common"))
        reader.allow(repo, enabled: true)
        try fixture.mark("expired")
        reader.refreshAccounts()
        let scan = try #require(reader.accountScan)
        reader.discover(repo)
        let read = try #require(reader.operation)
        await scan.value
        await read.value
        #expect(reader.connection == nil && reader.issue == .signIn)
        #expect(reader.access == nil && reader.discovery == nil && reader.allowed.isEmpty)
        try await fixture.connect("first")
        #expect(reader.connection?.identity.user.login == "first" && reader.discovery == nil)
    }

    @Test func malformedRowsAndFailedHostsLeaveOtherAccountsAvailable() throws {
        let data = Data(#"""
        {"hosts":{
          "github.com":[{"login":"first","active":true,"host":"github.com","state":"success"},
                        {"login":"FIRST","active":false,"state":"success"},null,
                        {"login":"--flag","active":false,"state":"success"},
                        {"login":"wrong","active":true,"host":"another.test","state":"success"}],
          "bad.example.test":"invalid",
          "https://other.test":[{"login":"not-a-host","active":true,"state":"success"}],
          "git.example.test":[{"login":"old","state":"refresh_expired","active":false,"error":"private diagnostic"},
                              {"login":"dev","active":true,"state":"timeout"}],
          "lab.ghe.com":[{"login":"dev_lab","active":true,"state":"success"}]
        }}
        """#.utf8)
        let result = try GitHubCLIAccount.decode(data)
        #expect(result.map(\.login) == ["first", "dev", "old", "dev_lab"])
        #expect(result.map(\.state) == [.success, .timeout, .expired, .success])
        #expect(result.map(\.site.kind) == [.cloud, .server, .server, .regional])
        #expect(!String(describing: result).contains("private diagnostic"))
        #expect(try GitHubCLIAccount.decode(Data(#"{"hosts":{}}"#.utf8)).isEmpty)
        #expect(throws: GitHubError.cliStatus) { try GitHubCLIAccount.decode(Data()) }
    }

    @Test func fallbackWithoutNoRefreshAndLegacyMixedExit() async throws {
        let fixture = try DiscoveryFixture()
        defer { fixture.close() }
        try fixture.mark("older")
        await fixture.scan()
        #expect(fixture.reader.accounts.count == 4)
        try fixture.mark("legacy")
        await fixture.scan()
        #expect(fixture.reader.accounts.map(\.login) == ["first", "dev", "stale"])
        #expect(fixture.reader.accounts.map(\.active) == [true, true, false])
        #expect(fixture.reader.accounts.last?.state == .error)
    }

    @Test func enterpriseReuseSeparatesAllowListsAndPullsByAccount() async throws {
        let fixture = try DiscoveryFixture()
        defer { fixture.close() }
        let reader = fixture.reader
        await fixture.scan()
        #expect(reader.accounts.count == 4 && reader.connection == nil && reader.candidate == nil)
        #expect(!fixture.has("listed-git.example.test") && !fixture.has("listed-github.com"))
        try await fixture.connect("dev")
        let account = try #require(reader.connection?.account)
        #expect(account.registration.site.kind == .server && account.registration.usesCLI)
        let enterprise = try #require(GitHubRepository("git.example.test/team/common"))
        let personal = try #require(GitHubRepository("github.com/team/common"))
        reader.allow(enterprise, enabled: true)
        reader.discover(enterprise)
        await reader.operation?.value
        #expect(reader.discovery?.items.first?.title == "dev")
        reader.selected = reader.discovery?.items.first?.id
        try await fixture.connect("first")
        #expect(reader.access?.repositories.contains(personal) == true)
        #expect(reader.allowed.isEmpty && reader.discovery == nil && reader.selected == nil)
        reader.allow(enterprise, enabled: true)
        #expect(reader.allowed.isEmpty)
        reader.allow(personal, enabled: true)
        try await fixture.connect("dev")
        #expect(reader.allowed == [enterprise] && reader.connection?.account == account)
        try await fixture.connect("dev_team")
        #expect(reader.connection?.account.registration.site.kind == .regional)
        #expect(reader.access?.repositories.contains(where: { $0.name == "dev_team/project" }) == true)
        try fixture.mark("expired")
        await fixture.scan()
        #expect(reader.connection?.identity.user.login == "dev_team")
        #expect(reader.accounts.first(where: { $0.login == "dev" })?.state == .error)
        try await fixture.connect("first")
        #expect(reader.allowed == [personal])
        #expect(!fixture.has("switch"))
    }

    @Test func inactiveChoiceRequiresExplicitSwitchAndClearsPriorSelection() async throws {
        let fixture = try DiscoveryFixture()
        defer { fixture.close() }
        let reader = fixture.reader
        await fixture.scan()
        try await fixture.connect("first")
        let personal = try #require(GitHubRepository("github.com/team/common"))
        reader.allow(personal, enabled: true)
        let inactive = try #require(reader.accounts.first(where: { $0.login == "second" }))
        reader.connect(inactive)
        #expect(!reader.busy && !fixture.has("switch"))
        reader.connect(inactive, switchCLI: true)
        await reader.operation?.value
        await reader.accountScan?.value
        #expect(fixture.has("switch"))
        #expect(reader.accounts.first?.login == "second" && reader.accounts.first?.active == true)
        #expect(reader.connection?.account.id == 72 && reader.allowed.isEmpty)
        reader.connect(inactive, switchCLI: true)
        #expect(!reader.busy)
    }

    @Test func failedVerificationDoesNotListOrClearAnotherHost() async throws {
        let fixture = try DiscoveryFixture()
        defer { fixture.close() }
        let reader = fixture.reader
        await fixture.scan()
        try await fixture.connect("first")
        let original = try #require(reader.connection)
        let row = try #require(reader.accounts.first(where: { $0.login == "dev" }))
        for marker in ["mismatch", "denied"] {
            try fixture.mark(marker)
            try await fixture.connect("dev")
            #expect(reader.accountIssues[row.id] == .signIn && reader.connection == original)
            #expect(!fixture.has("listed-git.example.test") && reader.access != nil)
        }
    }

    @Test func ssoAndMidReadIdentityChangeAreDistinctFailures() async throws {
        let fixture = try DiscoveryFixture()
        defer { fixture.close() }
        let reader = fixture.reader
        await fixture.scan()
        try fixture.mark("sso")
        try await fixture.connect("dev")
        #expect(reader.issue == .sso && reader.access == nil && reader.connection != nil)
        try fixture.mark("changed")
        try await fixture.connect("first")
        await reader.accountScan?.value
        #expect(reader.issue == .signIn && reader.connection == nil && reader.access == nil)
        #expect(reader.accounts.first?.login == "second")
        #expect(reader.allowed.isEmpty && reader.discovery == nil)
    }

    @Test func lostAuthorizationPurgesOnlyTheAffectedReaderAndRevokedSelection() async throws {
        let fixture = try DiscoveryFixture()
        defer { fixture.close() }
        let reader = fixture.reader
        await fixture.scan()
        try await fixture.connect("first")
        let personal = try #require(GitHubRepository("github.com/team/common"))
        reader.allow(personal, enabled: true)
        try await fixture.connect("dev")
        let enterprise = try #require(GitHubRepository("git.example.test/team/common"))
        reader.allow(enterprise, enabled: true)
        reader.discover(enterprise)
        await reader.operation?.value
        reader.selected = try #require(reader.discovery?.items.first?.id)
        reader.allow(enterprise, enabled: false)
        #expect(reader.selected == nil && reader.discovery == nil && reader.allowed.isEmpty)
        reader.allow(enterprise, enabled: true)
        try fixture.mark("expired")
        await fixture.scan()
        #expect(reader.connection == nil && reader.issue == .signIn && reader.access == nil)
        #expect(reader.allowed.isEmpty)
        try await fixture.connect("first")
        #expect(reader.allowed == [personal] && reader.issue == nil)
    }
}
