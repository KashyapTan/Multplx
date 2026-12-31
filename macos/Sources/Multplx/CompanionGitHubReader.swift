import SwiftUI
import CryptoKit

/// A workspace has one foreground reader. A single in-flight operation also serializes
/// rotating device grants. No sign-in, credentials or polling are started at launch.
@MainActor @Observable
final class CompanionGitHubReader {
    struct Connection: Equatable {
        let account: GitHubAccount
        let identity: GitHubAPI.Identity
    }
    private struct Watch {
        let target: NativeTarget
        var change: String
        var notice: WorkspaceNotice?
        var head: GitHubSnapshot.Key?
    }

    private let vault: any GitHubVault
    private let transport: any GitHubTransport
    private let defaults: UserDefaults
    private let cli: (GitHubSite) throws -> GitHubCLI
    private let bundledClient: String?
    let live: GitHubSessionPulls
    private(set) var cliExecutable: URL?
    private(set) var accounts: [GitHubCLIAccount] = []
    private(set) var accountScan: Task<Void, Never>?
    @ObservationIgnored private var changingIdentity = false
    private var scanPending = false
    var checkingAccounts: Bool { accountScan != nil || scanPending }
    @ObservationIgnored private var session = UUID()
    private(set) var scanIssue: GitHubError?
    var cliMissing: Bool { scanIssue == .cliMissing }
    private(set) var accountIssues: [String: GitHubError] = [:]
    private(set) var connecting: GitHubCLIAccount?
    // Each explicitly connected host retains its own verified CLI transport.
    private var connected: [GitHubSite: Connection] = [:]
    private var clients: [GitHubSite: GitHubAPI] = [:]
    private(set) var access: GitHubAccess?
    private(set) var checkingAccess = false
    private var api: GitHubAPI?
    private var pendingTokens: GitHubTokens?
    private(set) var operation: Task<Void, Never>?
    private var epoch = UUID()
    private var cache: [GitHubSnapshot.Key: GitHubSnapshot] = [:]
    private var watches: [GitHubPull: Watch] = [:]
    private weak var notices: Notices?
    private(set) var connection: Connection?
    private(set) var candidate: Connection?
    private(set) var removal: GitHubAccount?
    private(set) var device: (code: String, url: URL)?
    private(set) var refreshing: GitHubPull?
    private(set) var stale = Set<GitHubPull>()
    private(set) var issue: GitHubError?
    private(set) var discovery: GitHubOpenPulls?
    private(set) var notified: GitHubSnapshot.Key?
    var selected: GitHubPull?
    var busy: Bool { operation != nil }

    init(vault: any GitHubVault = GitHubKeychain(), transport: any GitHubTransport = GitHubTransportSession(),
         defaults: UserDefaults = .standard,
         bundledClient: String? = Bundle.main.object(forInfoDictionaryKey: "MultplxGitHubClientID") as? String,
         liveClock: GitHubLiveClock = GitHubLiveClock(),
         cli: @escaping (GitHubSite) throws -> GitHubCLI = GitHubCLI.installed) {
        self.live = GitHubSessionPulls(clock: liveClock)
        self.bundledClient = bundledClient
        self.cli = cli
        self.vault = vault
        self.transport = transport
        self.defaults = defaults
    }

    func standard(_ site: GitHubSite) -> GitHubRegistration {
        .standard(site, bundledClient: bundledClient)
    }

    private func index(_ registration: GitHubRegistration) -> String {
        "GitHubReader.\(registration.site.host)/\(registration.client)"
    }

    func saved(_ registration: GitHubRegistration) -> GitHubAccount? {
        guard !registration.usesCLI, let value = defaults.string(forKey: index(registration)), let id = UInt64(value) else { return nil }
        return .init(registration: registration, id: id)
    }

    func connection(for site: GitHubSite) -> Connection? {
        if let connection, connection.account.registration.site == site { return connection }
        guard connection?.account.registration.usesCLI != false else { return nil }
        return connected[site]
    }

    private func client(for connection: Connection) -> GitHubAPI? {
        if self.connection == connection { return api }
        return clients[connection.account.registration.site]
    }

    @ObservationIgnored private var submitting = Set<GitHubPull>()

    func perform(_ action: PullAction, key: GitHubSnapshot.Key, generation: UUID,
                 inScope: @MainActor () -> Bool) async throws {
        let pull = key.pull
        guard let connected = connection(for: pull.site), connected.account == key.account,
              key.account.registration.usesCLI, let api = client(for: connected),
              let details = live.details[pull], details.snapshot.key == key,
              generation == live.generation, inScope(), submitting.insert(pull).inserted else { throw GitHubError.moved }
        defer {
            submitting.remove(pull)
            if generation == live.generation { refreshSession([pull], focused: true) }
        }
        let command = try cli(pull.site)
        try await api.validate(action, key: key, identity: connected.identity, destination: details.summary.destination)
        guard generation == live.generation, inScope(), connection(for: pull.site) == connected,
              live.details[pull]?.snapshot.key == key else { throw GitHubError.moved }
        try await command.submit(action, key: key)
    }

    func snapshot(_ pull: GitHubPull) -> GitHubSnapshot? {
        cache.values.first { $0.key.account == connection(for: pull.site)?.account && $0.key.pull == pull }
    }

    func connectedAccount(for row: GitHubCLIAccount) -> Connection? {
        guard let saved = connected[row.site], row.active,
              saved.identity.user.login.lowercased() == row.login.lowercased() else { return nil }
        return saved
    }

    func prepareManualSignIn() {
        guard !busy, let current = connection, current.account.registration.usesCLI else { return }
        clearDetails()
        selected = nil
        connection = nil
        api = nil
        issue = nil
    }

    private func markCLIMissing() {
        scanIssue = .cliMissing
        accounts = []
        if connection?.account.registration.usesCLI == true {
            stale.formUnion(cache.keys.map(\.pull))
        }
    }

    func refreshAccounts() {
        // Status has its own read-only command and can overlap a widget read.
        // Only a change of foreground identity makes a pending result unsafe.
        if changingIdentity {
            scanPending = true
            return
        }
        guard accountScan == nil else { return }
        scanPending = false
        accountScan = Task {
            defer { if !Task.isCancelled { accountScan = nil } }
            do {
                // The executable is shared. Status intentionally has no hostname filter.
                let command = try cli(GitHubSite(GitHubSite.Kind.cloud.rawValue))
                let rows = try await command.accounts()
                try Task.checkCancellation()
                scanIssue = nil
                if issue == .cliMissing { issue = nil }
                accounts = rows
                accountIssues = accountIssues.filter { key, _ in rows.contains { $0.id == key } }
                for (site, saved) in connected {
                    let row = rows.first { $0.site == site && $0.active }
                    if let row, row.state == .success, connectedAccount(for: row) == saved { continue }
                    if let row, row.state == .timeout, connectedAccount(for: row) == saved {
                        if saved == connection { stale.formUnion(cache.keys.map(\.pull)); issue = .offline }
                        continue
                    }
                    // A concurrent CLI read can no longer represent the
                    // selected identity. Fence late replies and failures.
                    if saved == connection, busy { stopOperation() }
                    invalidate(saved)
                }
            } catch {
                guard !Task.isCancelled else { return }
                let failure = error as? GitHubError ?? .cliStatus
                if failure == .cliMissing { markCLIMissing() }
                else { scanIssue = failure }
            }
        }
    }

    private func invalidate(_ saved: Connection) {
        connected[saved.account.registration.site] = nil
        clients[saved.account.registration.site] = nil
        if connection != saved {
            live.reset()
            for key in Array(cache.keys) where key.account == saved.account {
                watches[key.pull] = nil
                discard(key.pull)
            }
        }
        if connection == saved {
            clearDetails()
            selected = nil
            connection = nil
            api = nil
            cliExecutable = nil
            issue = .signIn
        }
    }

    /// Publish an explicitly verified CLI identity immediately. Discovery may
    /// be unsupported or spend time checking unrelated, unreachable hosts.
    private func remember(_ verified: Connection, client: GitHubAPI) {
        let site = verified.account.registration.site
        let row = GitHubCLIAccount(site: site, login: verified.identity.user.login, active: true, state: .success)
        if let previous = connected[site], previous != verified { invalidate(previous) }
        connected[site] = verified
        clients[site] = client
        accountIssues[row.id] = nil
        if !accounts.contains(row) {
            for index in accounts.indices where accounts[index].site == site {
                accounts[index].active = false
            }
            if let index = accounts.firstIndex(where: { $0.id == row.id }) { accounts[index] = row }
            else { accounts.append(row) }
        }
    }

    /// Connect enables PR requests for the displayed
    /// identity. Selecting a different host must not switch that host's login.
    func connect(_ row: GitHubCLIAccount, switchCLI: Bool = false) {
        guard !busy, removal == nil, candidate == nil, connection?.account.registration.usesCLI != false,
              accounts.contains(row), row.active != switchCLI, row.state == .success else { return }
        connecting = row
        let previousIssue = issue
        start(changesIdentity: true, refreshAccountsAfter: switchCLI) { [self] in
            let client: GitHubAPI
            let identity: GitHubAPI.Identity
            let command: GitHubCLI
            let previous = connected[row.site]
            let expected = connectedAccount(for: row)
            do {
                command = try cli(row.site)
                guard command.site == row.site else { throw GitHubError.configuration }
                if switchCLI { try await command.activate(row) }
                client = GitHubAPI(.init(cli: row.site), transport: command)
                identity = try await client.verify(nil, expected: expected?.account)
                guard identity.user.login.lowercased() == row.login.lowercased() else { throw GitHubError.signIn }
                try Task.checkCancellation()
            } catch {
                // A failed check of a different host must never clear the
                // foreground account or its watches.
                guard !Task.isCancelled else { return }
                let failure = error as? GitHubError ?? .cliStatus
                issue = previousIssue
                if failure == .cliMissing {
                    markCLIMissing()
                    return
                }
                accountIssues[row.id] = failure
                if failure == .signIn { scanPending = true }
                if let previous, switchCLI || failure == .signIn { invalidate(previous) }
                return
            }
            let account = GitHubAccount(registration: client.registration, id: identity.user.id)
            let verified = Connection(account: account, identity: identity)
            remember(verified, client: client)
            if let current = connection, current != verified {
                clearDetails()
                selected = nil
            }
            if let selected, selected.site != row.site { self.selected = nil }
            issue = nil
            connection = verified
            api = client
            cliExecutable = command.executable
            access = nil
        }
    }

    private func finishOperation(reschedule: Bool = true) {
        operation = nil
        device = nil
        refreshing = nil
        checkingAccess = false
        connecting = nil
        changingIdentity = false
        if scanPending { refreshAccounts() }
        if reschedule { live.finishedOperation() }
    }

    private func stopOperation() {
        epoch = UUID()
        operation?.cancel()
        finishOperation(reschedule: false)
    }

    private func start(changesIdentity: Bool = false, refreshAccountsAfter: Bool = false, pullSession: UUID? = nil,
                       automatic: Bool = false, readOwner: Connection? = nil,
                       _ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        changingIdentity = changesIdentity
        if changesIdentity, let scan = accountScan {
            scan.cancel()
            accountScan = nil
            scanPending = true
        }
        if refreshAccountsAfter { scanPending = true }
        if !automatic { issue = nil }
        let current = epoch
        operation = Task {
            guard epoch == current else { return }
            defer { if epoch == current { finishOperation() } }
            do { try await work() }
            catch {
                guard epoch == current else { return }
                let failure = error as? GitHubError ?? .invalid
                if let pullSession, session != pullSession, failure != .signIn && failure != .privileges {
                    // A late PR failure belongs to the old conversation.
                    // Revoked credentials, however, affect the whole workspace.
                    return
                }
                if let owner = readOwner, owner != connection {
                    guard connection(for: owner.account.registration.site) == owner else { return }
                    if let refreshing { sessionFailure(refreshing, failure) }
                    if [.signIn, .privileges, .cliMissing].contains(failure) { invalidate(owner) }
                    return
                }
                issue = failure
                switch failure {
                case .cliMissing:
                    markCLIMissing()
                case .signIn, .privileges:
                    clearDetails()
                    if connection?.account.registration.usesCLI == true {
                        selected = nil
                        accountScan?.cancel()
                        accountScan = nil
                        scanPending = true
                    }
                    candidate = nil
                    pendingTokens = nil
                    if let account = connection?.account {
                        connection = nil
                        api = nil
                        do { try await forget(account) }
                        catch { issue = .keychain }
                    }
                case .offline, .rate:
                    stale.formUnion(cache.keys.map(\.pull))
                case .moved:
                    if let refreshing { discard(refreshing) }
                default:
                    clearDetails()
                    await api?.clear()
                }
            }
        }
    }

    func signIn(_ registration: GitHubRegistration, resume: Bool = false, login: Bool = false) {
        guard !busy, connection == nil, removal == nil, candidate == nil else { return }
        cliExecutable = nil
        if registration.usesCLI {
            start(changesIdentity: true, refreshAccountsAfter: login) { [self] in
                let command = try cli(registration.site)
                guard command.site == registration.site else { throw GitHubError.configuration }
                cliExecutable = command.executable
                if login {
                    try await command.login { [weak self] code, url in
                        await self?.present(code, url)
                    }
                }
                let client = GitHubAPI(registration, transport: command)
                let identity: GitHubAPI.Identity
                do { identity = try await client.verify(nil) }
                catch GitHubError.signIn { throw GitHubError.cliLogin }
                try Task.checkCancellation()
                api = client
                candidate = Connection(account: .init(registration: registration, id: identity.user.id), identity: identity)
            }
            return
        }
        let client = GitHubAPI(registration, transport: transport)
        api = client
        start { [self] in
            let account = resume ? saved(registration) : nil
            var tokens: GitHubTokens
            if let account {
                tokens = try await credentials(account, client)
            } else {
                guard !resume else { throw GitHubError.signIn }
                tokens = try await client.device { [weak self] code, url in
                    await self?.present(code, url)
                }
            }
            let identity = try await client.verify(tokens.access, expected: account)
            try Task.checkCancellation()
            pendingTokens = tokens
            candidate = Connection(account: .init(registration: registration, id: identity.user.id), identity: identity)
        }
    }

    private func present(_ code: String, _ url: URL) {
        if !Task.isCancelled { device = (code, url) }
    }

    func confirm(discoverAccess: Bool = false) {
        guard !busy, let candidate, let api else { return }
        start(changesIdentity: candidate.account.registration.usesCLI) { [self] in
            if candidate.account.registration.usesCLI {
                guard try await api.verify(nil, expected: candidate.account) == candidate.identity else {
                    throw GitHubError.signIn
                }
            } else {
                guard let tokens = pendingTokens else { throw GitHubError.signIn }
                try await vault.replace(tokens, for: candidate.account)
                try Task.checkCancellation()
                defaults.set(String(candidate.account.id), forKey: index(candidate.account.registration))
            }
            try Task.checkCancellation()
            if candidate.account.registration.usesCLI { remember(candidate, client: api) }
            connection = candidate
            self.candidate = nil
            pendingTokens = nil
            if discoverAccess && !candidate.account.registration.usesCLI { try await loadAccess(candidate, api) }
        }
    }

    func refreshAccess() {
        guard let connection, let api else { return }
        start { [self] in try await loadAccess(connection, api) }
    }

    private func loadAccess(_ connection: Connection, _ api: GitHubAPI) async throws {
        checkingAccess = true
        let token = try await accessToken(connection.account, api)
        let result = try await api.access(connection.account, identity: connection.identity, token: token)
        try Task.checkCancellation()
        guard self.connection == connection else { return }
        guard !connection.account.registration.usesCLI else { return }
        for repo in Set(access?.repositories ?? []).subtracting(result.repositories) {
            revoke(repo)
        }
        access = result
    }

    private func revoke(_ repository: GitHubRepository) {
        live.revoke(repository)
        stale = stale.filter { $0.site != repository.site || $0.repo != repository.name }
        if discovery?.repository == repository { discovery = nil }
        if selected?.site == repository.site && selected?.repo == repository.name { selected = nil }
        if notified?.pull.repo == repository.name { notified = nil }
        watches = watches.filter { $0.key.repo != repository.name }
        for key in Array(cache.keys) where key.pull.repo == repository.name { discard(key.pull) }
        publish()
    }

    private func accessToken(_ account: GitHubAccount, _ api: GitHubAPI) async throws -> String? {
        if account.registration.usesCLI {
            guard connection(for: account.registration.site)?.account == account else { throw GitHubError.signIn }
            return nil
        }
        return try await credentials(account, api).access
    }

    private func credentials(_ account: GitHubAccount, _ client: GitHubAPI) async throws -> GitHubTokens {
        let tokens = try await vault.load(account)
        if let expiry = tokens.expires, expiry.timeIntervalSinceNow <= 60 {
            let next = try await client.renew(tokens)
            try Task.checkCancellation()
            try await vault.replace(next, for: account)
            return next
        }
        return tokens
    }

    private func clearDetails() {
        access = nil
        clearPulls()
    }

    /// GitHub authorization belongs to the workspace. PR references,
    /// observations and notification targets belong to the conversation.
    func sessionChanged() {
        session = UUID()
        refreshing = nil
        selected = nil
        clearPulls()
    }

    private func clearPulls() {
        live.reset()
        discovery = nil
        cache.removeAll()
        stale.removeAll()
        watches.removeAll()
        notices?.updateGitHub([])
        notified = nil
    }

    func cancel() {
        guard connection == nil, removal == nil, !(candidate != nil && busy) else { return }
        stopOperation()
        cliExecutable = nil
        candidate = nil
        pendingTokens = nil
        api = nil
        issue = nil
    }

    func disconnect() {
        guard let account = connection?.account ?? removal else { return }
        stopOperation()
        connection = nil
        cliExecutable = nil
        removal = account
        clearDetails()
        api = nil
        selected = nil
        start { [self] in try await forget(account) }
    }

    private func forget(_ account: GitHubAccount) async throws {
        if account.registration.usesCLI {
            connected[account.registration.site] = nil
            clients[account.registration.site] = nil
            removal = nil
            return
        }
        removal = account
        try await vault.remove(account)
        try Task.checkCancellation()
        defaults.removeObject(forKey: index(account.registration))
        removal = nil
    }

    private func discard(_ pull: GitHubPull) {
        cache = cache.filter { $0.key.pull != pull }
        stale.remove(pull)
        watches[pull]?.notice = nil
        watches[pull]?.head = nil
        publish()
    }

    /// Explicit button action only. Reuse the foreground account, permission
    /// verification, serialized rotation and disconnect fencing of PR refresh.
    func discover(_ repository: GitHubRepository) {
        guard !busy, let connection, let api, repository.site == connection.account.registration.site else { return }
        if discovery?.repository != repository { discovery = nil }
        let requestedSession = session
        start(pullSession: requestedSession) { [self] in
            let token = try await accessToken(connection.account, api)
            let result = try await api.openPulls(repository, account: connection.account,
                                                 identity: connection.identity, token: token)
            try Task.checkCancellation()
            guard session == requestedSession, self.connection == connection, result.account == connection.account else { return }
            discovery = result
        }
    }

    func refresh(_ pull: GitHubPull) {
        guard !busy, let connection = connection(for: pull.site), let api = client(for: connection) else { return }
        refreshing = pull
        let requestedSession = session
        start(pullSession: requestedSession, readOwner: connection) { [self] in
            let token = try await accessToken(connection.account, api)
            let value = try await api.details(pull, account: connection.account, identity: connection.identity,
                                              token: token, viewer: false)
            let result = value.snapshot
            try Task.checkCancellation()
            guard session == requestedSession, self.connection(for: pull.site) == connection,
                  result.key.account == connection.account else { return }
            if live.summaries[pull] != nil { live.record(value.summary) }
            store(result)
        }
    }

    private func store(_ result: GitHubSnapshot) {
        let pull = result.key.pull
        cache = cache.filter { $0.key.pull != pull }
        if cache.count >= 32, let oldest = cache.values.min(by: { $0.observed < $1.observed }) {
            watches[oldest.key.pull] = nil
            discard(oldest.key.pull)
        }
        cache[result.key] = result
        stale.remove(pull)
        notify(result)
    }

    /// Only the foreground store can submit a batch. Keep the reader's
    /// authenticated operation and recheck authorization before publishing.
    func readSession(_ batch: GitHubSessionPulls.Batch) {
        guard !busy, let first = batch.pulls.first, let connection = connection(for: first.site),
              let api = client(for: connection), batch.pulls.allSatisfy({ $0.site == first.site }),
              live.current == batch, batch.pulls.allSatisfy(canRead) else { return }
        let requested = session
        start(pullSession: requested, automatic: true) { [self] in
            @MainActor func current() -> Bool {
                !Task.isCancelled && self.session == requested && self.connection(for: first.site) == connection
                    && self.live.current == batch && batch.pulls.allSatisfy(self.canRead)
            }
            guard current() else { return }
            do {
                let token = try await accessToken(connection.account, api)
                guard current() else { return }
                live.reading = true
                if batch.focused {
                    let value = try await api.details(first, account: connection.account, identity: connection.identity, token: token)
                    guard current() else { return }
                    live.record(value.summary, details: value)
                    store(value.snapshot)
                } else {
                    let results = try await api.summaries(batch.pulls, account: connection.account,
                                                          identity: connection.identity, token: token)
                    guard current() else { return }
                    for (pull, result) in results {
                        switch result {
                        case .success(let summary): reconcile(summary)
                        case .failure(let failure):
                            sessionFailure(pull, failure)
                        }
                    }
                }
            } catch {
                guard current() else { return }
                let failure = error as? GitHubError ?? .invalid
                for pull in batch.pulls { sessionFailure(pull, failure) }
                // Identity failures use the same revocation path as settings.
                if [.signIn, .privileges, .cliMissing].contains(failure) {
                    if self.connection == connection { throw failure }
                    invalidate(connection)
                }
            }
        }
    }

    /// A status refresh must not leave Settings showing a different PR state,
    /// or make old checks look newly verified. Preserve the last full check
    /// time so an existing watch can refresh on its original schedule.
    private func reconcile(_ summary: GitHubPullSummary) {
        let pull = summary.pull
        live.record(summary)
        guard let cached = snapshot(pull) else { stale.remove(pull); return }
        guard !summary.matches(cached) else { return }
        let sameHead = cached.key.sha == summary.sha
        if !sameHead { discard(pull) }
        let current = summary.snapshot(account: cached.key.account, checks: sameHead ? cached.checks : [],
                                       statuses: sameHead ? cached.statuses : [], reviews: sameHead ? cached.reviews : [],
                                       warnings: sameHead ? cached.warnings : ["Refresh to check this new commit."],
                                       checked: cached.observed)
        cache[current.key] = current
        stale.insert(pull)
    }

    private func sessionFailure(_ pull: GitHubPull, _ failure: GitHubError) {
        live.failed(pull, failure)
        switch failure {
        case .offline, .rate, .cliMissing: stale.insert(pull)
        default: discard(pull)
        }
    }

    func watching(_ pull: GitHubPull) -> Bool { watches[pull] != nil }

    func watch(_ pull: GitHubPull, target: NativeTarget, notices: Notices) {
        self.notices = notices
        if watching(pull) { watches[pull] = nil }
        else if let value = snapshot(pull), notices.enabled {
            watches[pull] = Watch(target: target, change: value.change)
        }
        publish()
    }

    private func publish() {
        notices?.updateGitHub(watches.values.compactMap(\.notice))
    }

    private func notify(_ result: GitHubSnapshot) {
        let key = result.key
        guard var watch = watches[key.pull], watch.change != result.change else { return }
        let fields = [key.account.registration.client, String(key.account.id), key.pull.label, key.sha, result.change]
        let hash = SHA256.hash(data: Data(fields.joined(separator: "\u{0}").utf8))
        let id = "github:" + hash.map { String(format: "%02x", $0) }.joined()
        watch.notice = WorkspaceNotice(key: id, title: "Pull request updated",
                                       body: "Open Multplx to see changes for \(key.sha.prefix(8)).", task: id)
        watch.change = result.change
        watch.head = key
        watches[key.pull] = watch
        publish()
    }

    func openNotice(_ key: String, in workspace: Workspace) -> Bool {
        guard key.hasPrefix("github:") else { return false }
        guard let watch = watches.values.first(where: { $0.notice?.task == key }),
              let head = watch.head, cache[head] != nil, connection(for: head.pull.site)?.account == head.account,
              workspace.host.snapshot?.agents.contains(where: {
                  let target = $0.target
                  return target.generation == watch.target.generation
                      && target.homeID == watch.target.homeID && target.conversationID == watch.target.conversationID
                      && target.taskID == watch.target.taskID && target.attemptID == watch.target.attemptID
                      && target.revision == watch.target.revision
              }) == true else { return true }
        if watch.target.taskID == "main" { workspace.showConversation(nil) }
        else if let task = workspace.store.snapshot?.tasks.first(where: { $0.key == PortfolioTask.key(for: watch.target) }) {
            workspace.showConversation(WorkerChatTarget(task: task, statePath: workspace.store.snapshot?.statePath))
        } else { return true }
        selected = head.pull
        notified = head
        workspace.showGitHubPanel()
        return true
    }
}
