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
    private(set) var cliExecutable: URL?
    private(set) var access: GitHubAccess?
    private(set) var allowed = Set<GitHubRepository>()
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
         cli: @escaping (GitHubSite) throws -> GitHubCLI = GitHubCLI.installed) {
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

    func snapshot(_ pull: GitHubPull) -> GitHubSnapshot? {
        cache.values.first { $0.key.account == connection?.account && $0.key.pull == pull }
    }

    private func start(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        issue = nil
        let current = epoch
        operation = Task {
            defer {
                if epoch == current { operation = nil; device = nil; refreshing = nil; checkingAccess = false }
            }
            do { try await work() }
            catch {
                guard epoch == current else { return }
                let failure = error as? GitHubError ?? .invalid
                issue = failure
                switch failure {
                case .signIn, .privileges:
                    clearDetails()
                    candidate = nil
                    pendingTokens = nil
                    if let account = connection?.account {
                        connection = nil
                        api = nil
                        do { try await forget(account) }
                        catch { issue = .keychain }
                    }
                case .selection: break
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
            start { [self] in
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
        start { [self] in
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
            connection = candidate
            self.candidate = nil
            pendingTokens = nil
            if discoverAccess { try await loadAccess(candidate, api) }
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
        for repo in allowed.subtracting(result.repositories) { allow(repo, enabled: false) }
        access = result
    }

    func allow(_ repository: GitHubRepository, enabled: Bool) {
        guard let connection, connection.account.registration.usesCLI, access?.repositories.contains(repository) == true else { return }
        if enabled {
            if issue == .selection { issue = nil }
            allowed.insert(repository)
        } else {
            allowed.remove(repository)
            if discovery?.repository == repository { discovery = nil }
            for key in Array(cache.keys) where key.pull.repo == repository.name { discard(key.pull) }
        }
    }

    private func accessToken(_ account: GitHubAccount, _ api: GitHubAPI, repo: String? = nil) async throws -> String? {
        if account.registration.usesCLI {
            if let repo, !allowed.contains(where: { $0.name == repo }) { throw GitHubError.selection }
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
        allowed.removeAll()
        discovery = nil
        cache.removeAll()
        stale.removeAll()
        watches.removeAll()
        notices?.updateGitHub([])
        notified = nil
    }

    func cancel() {
        guard connection == nil, removal == nil, !(candidate != nil && busy) else { return }
        epoch = UUID()
        operation?.cancel()
        operation = nil
        cliExecutable = nil
        device = nil
        candidate = nil
        pendingTokens = nil
        api = nil
        issue = nil
    }

    func disconnect() {
        guard let account = connection?.account ?? removal else { return }
        epoch = UUID()
        operation?.cancel()
        operation = nil
        connection = nil
        cliExecutable = nil
        removal = account
        refreshing = nil
        checkingAccess = false
        clearDetails()
        api = nil
        selected = nil
        start { [self] in try await forget(account) }
    }

    private func forget(_ account: GitHubAccount) async throws {
        if account.registration.usesCLI {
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
        discovery = nil
        start { [self] in
            let token = try await accessToken(connection.account, api, repo: repository.name)
            let result = try await api.openPulls(repository, account: connection.account,
                                                 identity: connection.identity, token: token)
            try Task.checkCancellation()
            guard self.connection == connection else { return }
            discovery = result
        }
    }

    func refresh(_ pull: GitHubPull) {
        guard !busy, let connection, let api, connection.account.registration.site == pull.site else { return }
        refreshing = pull
        start { [self] in
            let token = try await accessToken(connection.account, api, repo: pull.repo)
            let result = try await api.read(pull, account: connection.account, identity: connection.identity, token: token)
            try Task.checkCancellation()
            cache = cache.filter { $0.key.pull != pull }
            if cache.count >= 32, let oldest = cache.values.min(by: { $0.observed < $1.observed }) {
                watches[oldest.key.pull] = nil
                discard(oldest.key.pull)
            }
            cache[result.key] = result
            stale.remove(pull)
            notify(result)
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
              let head = watch.head, cache[head] != nil, connection?.account == head.account,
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
