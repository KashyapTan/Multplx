import AppKit
import Combine

@MainActor final class ProviderConnections: ObservableObject {
    private struct Request: Encodable, Sendable {
        let target: NativeTarget
        let provider: String
        var path: String?
        var expectedVersion: String?
        var connectID: String?
        var account: String?
    }

    struct AccountReview: Identifiable, Equatable {
        let id = UUID().uuidString
        fileprivate let target: NativeTarget
        fileprivate let account: String
        fileprivate let version: String
        let source: ProviderSignIn
        let display: String
        let provider: ChatHarness
        let planApproved: Bool
        var disconnect: Bool { source == .cli || provider != .codex }
    }

    private struct Login {
        let target: NativeTarget
        let provider: ChatHarness
        let id: String
        let version: String
        let source: ProviderSignIn
        var authorization: URL?
    }

    enum Browser { case ready, waiting, failed }
    enum Discovery: Equatable {
        case checking, complete(ProviderScan), failed

        var scan: ProviderScan? {
            if case .complete(let scan) = self { return scan }
            return nil
        }
    }
    struct Recovery: Equatable {
        let target: NativeTarget
        var replacing: String?
        var preferred: ProviderCandidate?
        var rejected: [ProviderCandidate: String] = [:]
        var accounts: [ProviderSignIn: String] = [:]

        func selection(in scan: ProviderScan?) -> ProviderCandidate? {
            guard let scan else { return nil }
            if let preferred, scan.copies.contains(preferred) { return preferred }
            return scan.copies.first { rejected[$0] == nil && $0.version != replacing }
        }
    }
    @Published private var recovery: [ChatHarness: Recovery] = [:]
    @Published private(set) var browser: Browser?
    @Published private var discoveries: [ChatHarness: Discovery] = [:]
    private var lookupTarget: [ChatHarness: NativeTarget] = [:]
    private var lookup: [ChatHarness: Task<Void, Never>] = [:]
    private var lookupID: [ChatHarness: UUID] = [:]
    private var downloading = false
    @Published private(set) var refreshingUsage: ChatHarness?
    @Published private var usageFailure: String?
    private var pendingUsage: AccountReview?
    @Published private(set) var changingPlan = false
    @Published private(set) var signingOut = false
    @Published private(set) var pendingSignOut: AccountReview?
    @Published private(set) var active: ChatHarness?
    @Published private var messages: [ChatHarness: String] = [:]
    private weak var host: NativeHostStore?
    private let consent: (@MainActor (ProviderPrompt) async -> ProviderPrompt.Consent)?
    private let open: @MainActor (URL) -> Bool
    private let loginTimeout: Duration
    private var preparation: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var login: Login?
    private var cancelled = false
    private var interrupted = false
    private var attemptedSource: [ChatHarness: ProviderSignIn] = [:]

    init(loginTimeout: Duration = .seconds(300),
         consent: (@MainActor (ProviderPrompt) async -> ProviderPrompt.Consent)? = nil,
         open: @escaping @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.loginTimeout = loginTimeout
        self.consent = consent
        self.open = open
    }

    func bind(host: NativeHostStore) {
        guard self.host == nil else { return }
        self.host = host
        host.addObserver { [weak self] _ in
            self?.objectWillChange.send()
            self?.observeLogin()
            self?.reconcileSignOut()
            for harness in ChatHarness.allCases { self?.discover(harness) }
        }
    }

    /// Only metadata, once per eligible workspace target. Never cancel a read
    /// on the host pipe. Discard its result if the target or attempt changed.
    private func discover(_ harness: ChatHarness, again: Bool = false) {
        guard let host, host.isReady, let target = host.snapshot?.main?.target else { return }
        if let state = recovery[harness], state.target != target || info(harness)?.state == "connected" {
            recovery[harness] = nil
        }
        guard let provider = info(harness), provider.supportsSetup, provider.reviewingPackage(recovery[harness]) else {
            if recovery[harness]?.replacing != nil { recovery[harness]?.replacing = nil }
            lookupTarget[harness] = nil
            lookup[harness] = nil
            lookupID[harness] = UUID()
            return
        }
        guard lookupTarget[harness] != target || again else { return }
        lookupTarget[harness] = target
        let id = UUID()
        lookupID[harness] = id
        discoveries[harness] = .checking
        lookup[harness] = Task { [weak self] in
            let result: Discovery
            do {
                result = .complete(try await ProviderCandidate.detect(harness, host: host, target: target))
            } catch {
                result = .failed
            }
            guard let self, self.lookupID[harness] == id else { return }
            self.lookup[harness] = nil
            guard host.hasLiveSnapshot, host.snapshot?.main?.target == target, self.info(harness)?.reviewingPackage(self.recovery[harness]) == true else {
                self.lookupTarget[harness] = nil
                self.discoveries[harness] = .failed
                return
            }
            self.discoveries[harness] = result
        }
    }

    var setup: ProviderSetup { setup(for: .codex) }
    var currentProvider: ChatHarness {
        host?.snapshot?.main.flatMap { ChatHarness(rawValue: $0.provider) } ?? .codex
    }
    var availableProviders: [ChatHarness] {
        ChatHarness.allCases.filter { info($0)?.supportsSetup == true && info($0)?.state != "unavailable" }
    }

    func setup(for harness: ChatHarness) -> ProviderSetup {
        ProviderSetup(target: host?.hasLiveSnapshot == true ? host?.snapshot?.main?.target : nil,
                      provider: info(harness), discovery: discoveries[harness] ?? .checking,
                      browser: active == harness ? browser : nil, active: active == harness,
                      interrupted: interrupted && notice(harness) != nil, cancelling: cancelled,
                      notice: notice(harness), hostError: host?.problem?.message, attemptedSource: attemptedSource[harness],
                      harness: harness, blocked: active != nil && active != harness, recovery: recovery[harness])
    }

    func select(_ action: ProviderSetup.Action, from review: ProviderSetup) {
        let harness = review.harness
        guard setup(for: harness) == review, review.offers(action) else { return }
        switch action {
        case .verifyAccount:
            guard let account = reviewAccount(harness) else { return }
            Task { await self.verify(account) }
        case .approvePlan:
            guard let account = reviewSignOut(.cursor) else { return }
            Task { await self.changePlan(account, approved: true) }
        case .open: openSignIn()
        case .changePackage:
            guard let target = host?.snapshot?.main?.target, let info = info(harness), info.canReplaceFailedPackage else { return }
            recovery[harness, default: Recovery(target: target)].replacing = info.version
            recovery[harness]?.preferred = nil
            discover(harness, again: true)
        case .keepPackage:
            recovery[harness]?.replacing = nil
            discover(harness)
        case .review(let copy):
            guard let target = host?.snapshot?.main?.target else { return }
            recovery[harness, default: Recovery(target: target)].preferred = copy
            messages[harness] = nil
        case .check:
            messages[harness] = nil
            recovery[harness]?.rejected.removeAll()
            recovery[harness]?.preferred = nil
            if host?.isReady == true, info(harness)?.reviewingPackage(recovery[harness]) == true {
                discover(harness, again: true)
            } else {
                Task { await self.refresh() }
            }
        case .cancel: cancel()
        case .differentClaudeAccount:
            prepare(harness, update: false, selection: .connect, retryPrivateLogin: true)
        case .use(let choice): prepare(harness, update: false, selection: choice)
        case .useCLI(let choice): prepare(harness, update: false, selection: choice, source: .cli)
        }
    }

    private func info(_ provider: ChatHarness) -> NativeProviderInfo? {
        host?.snapshot?.providers.first { $0.id == provider.rawValue }
    }

    func status(_ provider: ChatHarness) -> ProviderStatus {
        guard let host, host.snapshot != nil else { return .checking }
        return host.hasLiveSnapshot ? ProviderAccount(info(provider)).status : .unknown
    }

    func models(_ provider: ChatHarness) -> [String] {
        status(provider) == .connected ? ProviderAccount(info(provider)).models : []
    }

    func notice(_ provider: ChatHarness) -> String? { messages[provider] }

    func message(_ provider: ChatHarness) -> String? {
        notice(provider) ?? host?.problem?.message ?? info(provider)?.reason
    }

    func refresh(rescan: Bool = false) async {
        await host?.refresh()
        if active == nil && !signingOut && pendingSignOut == nil {
            messages.removeAll()
            interrupted = false
            if rescan {
                for harness in ChatHarness.allCases where lookup[harness] == nil {
                    discover(harness, again: true)
                }
            }
        }
    }

    private func reviewAccount(_ provider: ChatHarness = .codex) -> AccountReview? {
        guard host?.isReady == true else { return nil }
        return displayedAccount(provider)
    }

    /// Keeps the account controls mounted during a routine cursor refresh.
    /// Every action rechecks readiness and the reviewed account at submission.
    func displayedAccount(_ provider: ChatHarness) -> AccountReview? {
        guard !changingPlan, !signingOut, active == nil, pendingSignOut == nil, refreshingUsage == nil,
              let host, host.hasLiveSnapshot,
              let target = host.snapshot?.main?.target, let original = info(provider),
              original.state == "connected" || status(provider) == .verificationRequired,
              let source = original.accountSource, original.allows(source),
              let account = original.account, !account.isEmpty,
              let version = original.version, !version.isEmpty else { return nil }
        return AccountReview(target: target, account: account, version: version, source: source,
                             display: ProviderAccount(original).display, provider: provider, planApproved: original.planApproved)
    }

    func reviewSignOut(_ provider: ChatHarness = .codex) -> AccountReview? { reviewAccount(provider) }

    func changePlan(_ review: AccountReview, approved: Bool) async {
        struct Plan: Encodable, Sendable {
            let target: NativeTarget
            let provider, account, authSource: String
            let approved: Bool
        }
        guard review.provider == .cursor, review.source == .workspace, review.planApproved != approved,
              reviewAccount(.cursor) != nil, matches(review), let host,
              status(.cursor) == (approved ? .planReview : .connected) else { return }
        changingPlan = true
        defer { changingPlan = false }
        messages[.cursor] = nil
        do {
            let plan = Plan(target: review.target, provider: "cursor", account: review.account,
                            authSource: review.source.rawValue, approved: approved)
            let receipt: NativeReceipt = try await host.request("approve_plan", plan)
            guard receipt.status == "saved", host.isReady, host.snapshot?.main?.target == review.target,
                  let current = info(.cursor), current.account == review.account, current.accountSource == review.source,
                  current.version == review.version, current.planApproved == approved,
                  status(.cursor) == (approved ? .connected : .planReview) else { throw NativeHostError.stale }
        } catch {
            messages[.cursor] = "Couldn’t confirm Cursor plan access. Check the account and finish active work before trying again."
        }
    }

    func canRefreshUsage(_ provider: ChatHarness) -> Bool {
        provider == .codex && status(provider) == .connected && reviewAccount() != nil
    }

    func usageMessage(_ provider: ChatHarness) -> String? {
        provider == .codex ? usageFailure : nil
    }

    func refreshUsage(_ provider: ChatHarness) async {
        guard provider == .codex, status(provider) == .connected, let host, let current = reviewAccount() else { return }
        let review = pendingUsage ?? current
        guard matches(review) else {
            pendingUsage = nil
            usageFailure = "The account or workspace changed. Check usage again."
            return
        }
        refreshingUsage = provider
        defer { refreshingUsage = nil }
        let previous = info(provider)?.usage?.observedAtMs
        do {
            let response: NativeReceipt = try await host.request("refresh_usage",
                Request(target: review.target, provider: provider.rawValue, account: review.account), id: review.id)
            if response.status == "pending" {
                pendingUsage = review
                usageFailure = "Usage refresh is pending. Check again for the result."
                return
            }
            pendingUsage = nil
            guard response.status == "saved", matches(review), let sample = info(provider)?.usage,
                  sample.observedAtMs >= (previous ?? 0) else { throw NativeHostError.stale }
            usageFailure = nil
        } catch {
            pendingUsage = nil
            usageFailure = "Usage couldn’t be verified. Any earlier reading may be out of date."
            await host.refresh()
        }
    }

    private func verify(_ review: AccountReview) async {
        let provider = review.provider
        guard let host, !changingPlan, active == nil, refreshingUsage == nil, pendingSignOut == nil, !signingOut,
              status(provider) == .verificationRequired, matches(review) else { return }
        refreshingUsage = provider
        messages[provider] = "Checking the original account…"
        defer { refreshingUsage = nil }
        do {
            let receipt: NativeReceipt = try await host.request("verify_account",
                Request(target: review.target, provider: provider.rawValue, account: review.account), id: review.id)
            // Cursor drops plan permission when the login becomes uncertain.
            // Verifying the original identity never authorizes charges.
            guard receipt.status == "saved", host.isReady, status(provider) == (provider == .cursor ? .planReview : .connected),
                  let current = info(provider), current.account == review.account, current.version == review.version,
                  current.accountSource == review.source, host.snapshot?.main?.target == review.target else {
                throw NativeHostError.stale
            }
            messages[provider] = nil
            if provider == .codex {
                usageFailure = nil
                pendingUsage = nil
            }
        } catch {
            await host.refresh()
            messages[provider] = info(provider)?.reason ?? "Couldn’t verify the original account. Check the sign-in or disconnect it in Settings."
        }
    }

    private func matches(_ review: AccountReview) -> Bool {
        guard let host, host.isReady, review.target == host.snapshot?.main?.target,
              let current = info(review.provider), current.version == review.version else { return false }
        return current.account == review.account && current.accountSource == review.source &&
            ProviderAccount(current).display == review.display && current.planApproved == review.planApproved
    }

    private func reconcileSignOut() {
        guard !signingOut, let pendingSignOut, let host, host.isReady else { return }
        let current = info(pendingSignOut.provider)
        if pendingSignOut.target != host.snapshot?.main?.target ||
            (current?.account != nil && !matches(pendingSignOut)) {
            self.pendingSignOut = nil
            messages[pendingSignOut.provider] = "The workspace or account changed. Check the current account before continuing."
        }
    }

    /// Only an explicit pending receipt permits checking the same request again.
    /// Never create a second operation to check an uncertain result.
    func signOut(_ review: AccountReview) async {
        guard !changingPlan, !signingOut, active == nil, refreshingUsage == nil, let host, host.isReady else { return }
        if let pendingSignOut {
            guard review == pendingSignOut, host.snapshot?.main?.target == review.target else { return }
        } else {
            guard matches(review), info(review.provider)?.state == "connected" ||
                    (review.disconnect && status(review.provider) == .verificationRequired) else {
                messages[review.provider] = "The workspace or account changed. Review the current account before signing out."
                return
            }
        }
        pendingUsage = nil
        usageFailure = nil
        signingOut = true
        defer { signingOut = false }
        messages[review.provider] = review.disconnect ? "Disconnecting…" : "Checking sign-out…"
        do {
            let response: NativeReceipt = try await host.request(review.disconnect ? "disconnect" : "sign_out",
                Request(target: review.target, provider: review.provider.rawValue, account: review.account), id: review.id)
            if response.status == "pending" {
                pendingSignOut = review
                messages[review.provider] = review.disconnect
                    ? "Disconnect is pending. Check again before connecting another account."
                    : "Sign-out is pending. Check again before connecting another account."
                return
            }
            pendingSignOut = nil
            guard response.status == "saved", host.isReady, let current = info(review.provider),
                  host.snapshot?.main?.target == review.target, current.account == nil, current.authSource == nil,
                  current.models.isEmpty, ["signed_out", "installed"].contains(current.state)
            else { throw NativeHostError.stale }
            attemptedSource[review.provider] = nil
            interrupted = false
            let identity = review.source == .cli ? review.provider.displayName + " CLI" : "private"
            messages[review.provider] = review.disconnect
                ? "Disconnected from Multplx. Your \(identity) sign-in is unchanged."
                : "Signed out. Existing chats still require their original account and workspace."
        } catch {
            pendingSignOut = nil
            messages[review.provider] = review.disconnect
                ? "Disconnect couldn’t be confirmed. Check your account and finish any active work before trying again."
                : "Sign-out couldn’t be confirmed. Check the current account and finish any active work before trying again."
        }
    }

    func connect(_ provider: ChatHarness) {
        prepare(provider, update: false)
    }

    func updateCodex() {
        prepare(.codex, update: true)
    }

    private func prepare(_ provider: ChatHarness, update: Bool, selection: ProviderPrompt.Consent? = nil,
                         source: ProviderSignIn = .workspace, retryPrivateLogin: Bool = false) {
        guard !changingPlan, active == nil, !signingOut, refreshingUsage == nil, pendingSignOut == nil, let host, host.isReady,
              let target = host.snapshot?.main?.target,
              let original = info(provider) else { return }
        if update {
            guard ProviderDownload.canUpdate(original.version), ["installed", "connected", "signed_out"].contains(original.state) else { return }
        }
        if update && original.state == "connected" && original.accountSource != .workspace { return }
        guard original.allows(source), provider == .codex || selection != nil else { return }
        let acquire = update || original.reviewingPackage(recovery[provider])
        guard !retryPrivateLogin || (!acquire && source == .workspace && original.canSwitchClaudeAccount) else { return }
        guard acquire || ["installed", "signed_out", "failed"].contains(original.state)
        else { return }
        pendingUsage = nil
        usageFailure = nil
        active = provider
        cancelled = false
        interrupted = false
        attemptedSource[provider] = source
        messages[provider] = nil
        preparation = Task { [self] in
            defer { preparation = nil }
            var adopting: ProviderCandidate?
            var connecting = false
            do {
                var candidate: ProviderCandidate?
                if acquire && !update {
                    await lookup[provider]?.value
                    guard !cancelled else { throw CancellationError() }
                    guard lookupTarget[provider] == target, host.isReady, host.snapshot?.main?.target == target,
                          original == info(provider) else { throw host.problem ?? NativeHostError.stale }
                    let state = recovery[provider] ?? Recovery(target: target)
                    candidate = state.selection(in: discoveries[provider]?.scan)
                }
                let prompt = ProviderPrompt(provider: provider, acquire: acquire, update: update,
                                            candidate: candidate, lookupFailed: discoveries[provider] == .failed)
                let choice: ProviderPrompt.Consent
                if let consent { choice = await consent(prompt) }
                else if selection == .choose { choice = await ProviderPrompt.pickPackage(provider) }
                else if let selection { choice = selection }
                else { choice = await prompt.present() }
                guard !cancelled, choice != .cancel else { throw CancellationError() }
                guard source != .cli || !acquire || choice == .detected || choice == .download || selection == .choose else {
                    throw NativeHostError.stale
                }
                guard host.isReady, host.snapshot?.main?.target == target, original == info(provider) else {
                    throw NativeHostError.stale
                }
                var download: ProviderDownload.Staged?
                defer { download?.remove() }
                if acquire {
                    let path: String
                    var expectedVersion: String?
                    switch choice {
                    case .detected:
                        guard let candidate else { throw NativeHostError.stale }
                        adopting = candidate
                        path = candidate.path
                        expectedVersion = candidate.version
                    case .download:
                        messages[provider] = "Downloading and verifying " + provider.packageName + "…"
                        downloading = true
                        defer { downloading = false }
                        let staged = try await ProviderDownload.fetch(provider)
                        download = staged
                        path = staged.executable.path
                    case .existing(let url) where url.isFileURL: path = url.path
                    default: throw CancellationError()
                    }
                    guard !cancelled, host.snapshot?.main?.target == target, original == info(provider) else {
                        throw NativeHostError.stale
                    }
                    messages[provider] = provider == .cursor
                        ? "Verifying Cursor Agent… Checking the package with Cursor may take a minute."
                        : "Verifying the provider package…"
                    let receipt: NativeReceipt = try await host.request("adopt_provider",
                        Request(target: target, provider: provider.rawValue, path: path, expectedVersion: expectedVersion))
                    guard receipt.status == "saved", info(provider)?.state == "installed",
                          download == nil || info(provider)?.version == ProviderDownload.version(for: provider),
                          adopting?.build == nil || info(provider)?.version == adopting?.build else {
                        throw NativeHostError(code: "unconfirmed", message: info(provider)?.reason ?? "The provider installation couldn’t be confirmed. Check the version and try again.")
                    }
                } else if choice != .connect { throw CancellationError() }
                guard !cancelled else { throw CancellationError() }
                guard host.isReady, host.snapshot?.main?.target == target, acquire || original == info(provider),
                      let installed = info(provider), let version = installed.version, !version.isEmpty,
                      installed.supportsCLILogin == original.supportsCLILogin,
                      installed.supportsPrivateLogin == original.supportsPrivateLogin, installed.allows(source) else { throw NativeHostError.stale }
                let id = UUID().uuidString
                adopting = nil
                connecting = true
                messages[provider] = source == .cli ? "Checking your \(provider.displayName) CLI profile…" : "Checking the account and models…"
                let receipt = try await host.connect(installed, target: target, source: source,
                                                     priorAccount: original.account, id: id,
                                                     inheritPersonalInstructions: provider == .codex,
                                                     approveCodexHooks: provider == .codex,
                                                     approveCodexWorkspace: provider == .codex && source == .cli,
                                                     retryPrivateLogin: retryPrivateLogin)
                guard receipt.status == "saved", receipt.id == id else { throw NativeHostError.stale }
                login = Login(target: target, provider: provider, id: id, version: version, source: source)
                if cancelled { endLogin("Connection cancelled.") }
                else {
                    deadline = Task { [weak self, loginTimeout] in
                        do { try await Task.sleep(for: loginTimeout) } catch { return }
                        self?.endLogin("Sign-in expired. Connect again when ready.")
                    }
                    observeLogin()
                }
            } catch {
                let failure = (error as? NativeHostError)?.message
                    ?? (error as? ProviderDownload.Failure)?.errorDescription
                    ?? (error is URLError ? "Download failed. Check your network connection and try again."
                        : "Couldn’t verify the provider. Check the installation and try again.")
                if !cancelled, !(error is CancellationError), host.snapshot?.main?.target == target {
                    if let adopting {
                        recovery[provider, default: Recovery(target: target)].rejected[adopting] = failure
                        recovery[provider]?.preferred = nil
                    } else if connecting {
                        recovery[provider, default: Recovery(target: target)].accounts[source] = failure
                    }
                }
                finish(cancelled || error is CancellationError ? "Connection cancelled." : failure)
                if acquire && !update && !cancelled && !(error is CancellationError) { discover(provider, again: true) }
            }
        }
    }

    private func observeLogin() {
        guard let login else { return }
        if let host, host.hasLiveSnapshot && !host.isReady { return }
        guard let host, host.isReady, host.snapshot?.main?.target == login.target,
              let current = info(login.provider), current.version == login.version else {
            finish("The workspace or provider changed. Check the connection again.")
            return
        }
        if current.state != "connecting" {
            if current.state == "failed", let reason = current.reason {
                recovery[login.provider, default: Recovery(target: login.target)].accounts[login.source] = reason
            }
            finish([.connected, .planReview].contains(status(login.provider)) ? nil : current.reason ?? "Couldn’t verify the account and model list.")
            return
        }
        guard current.connectID == login.id else {
            finish("The sign-in request changed. Check the connection again.")
            return
        }
        guard current.accountSource == login.source, login.source != .cli || current.loginURL == nil else {
            endLogin("The requested sign-in method couldn’t be confirmed.")
            return
        }
        guard let raw = current.loginURL else {
            if browser != nil { browser = nil }
            return
        }
        guard let url = ProviderAccount.authorizationURL(raw, provider: login.provider),
              login.authorization == nil || login.authorization == url else {
            endLogin("The sign-in page couldn’t be verified. Start again.")
            return
        }
        if browser == nil {
            self.login?.authorization = url
            browser = .ready
            messages[login.provider] = "Continue in your browser to sign in to ChatGPT."
        }
    }

    private func openSignIn() {
        guard let login, login.source == .workspace, let url = login.authorization, browser != nil, !cancelled,
              let host, host.isReady, host.snapshot?.main?.target == login.target,
              let current = info(login.provider), current.state == "connecting", current.accountSource == .workspace,
              current.connectID == login.id, current.version == login.version,
              current.loginURL == url.absoluteString else { return }
        if open(url) {
            browser = .waiting
            messages[login.provider] = "Checking your sign-in… This page updates automatically."
        } else {
            browser = .failed
            messages[login.provider] = "Couldn’t open your browser. Try opening auth.openai.com again."
        }
    }

    func cancel() {
        guard let active, !cancelled else { return }
        cancelled = true
        if login != nil { endLogin("Connection cancelled.") }
        else if downloading { preparation?.cancel() }
        else { messages[active] = "Cancelling setup… Waiting for the current check to finish." }
    }

    private func endLogin(_ message: String) {
        guard let login else { return }
        cancelled = true
        self.login = nil
        browser = nil
        deadline?.cancel()
        messages[login.provider] = "Cancelling sign-in…"
        Task {
            guard let host, host.isReady, host.snapshot?.main?.target == login.target,
                  info(login.provider)?.connectID == login.id,
                  let reply: NativeReceipt = try? await host.request("cancel_login",
                    Request(target: login.target, provider: login.provider.rawValue, connectID: login.id)),
                  reply.status == "saved" else {
                finish("Cancellation is unconfirmed. Check the account again.")
                return
            }
            if login.provider != .codex && login.source == .workspace {
                finish("Stopped checking sign-in. Close any browser sign-in window separately.")
            } else {
                finish(message)
            }
        }
    }

    private func finish(_ message: String?) {
        deadline?.cancel()
        deadline = nil
        login = nil
        browser = nil
        interrupted = message != nil
        if let active { messages[active] = message }
        active = nil
    }
}
