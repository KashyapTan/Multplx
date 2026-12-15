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
        var disconnect: Bool { source == .cli }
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
    enum Discovery: Equatable { case checking, detected(ProviderCandidate), missing, failed }
    @Published private(set) var browser: Browser?
    @Published private(set) var discovery: Discovery = .checking
    private var lookupTarget: NativeTarget?
    private var lookup: Task<Void, Never>?
    private var lookupID = UUID()
    private var downloading = false
    @Published private(set) var refreshingUsage: ChatHarness?
    @Published private var usageFailure: String?
    private var pendingUsage: AccountReview?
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
    private var attemptedSource: ProviderSignIn?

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
            self?.discover()
        }
    }

    /// Only metadata, once per eligible workspace target. Never cancel a read
    /// on the host pipe. Discard its result if the target or attempt changed.
    private func discover(again: Bool = false) {
        guard let host, host.isReady, let target = host.snapshot?.main?.target else { return }
        guard let provider = info(.codex), provider.needsPackage else {
            lookupTarget = nil
            lookup = nil
            lookupID = UUID()
            return
        }
        guard lookupTarget != target || again else { return }
        lookupTarget = target
        let id = UUID()
        lookupID = id
        discovery = .checking
        lookup = Task { [weak self] in
            let result: Discovery
            do {
                let candidate = try await ProviderCandidate.detectCodex(host: host, target: target)
                result = candidate.map(Discovery.detected) ?? .missing
            } catch {
                result = .failed
            }
            guard let self, self.lookupID == id else { return }
            self.lookup = nil
            guard host.isReady, host.snapshot?.main?.target == target, self.info(.codex)?.needsPackage == true else {
                self.lookupTarget = nil
                self.discovery = .failed
                return
            }
            self.discovery = result
        }
    }

    var setup: ProviderSetup {
        ProviderSetup(target: host?.isReady == true ? host?.snapshot?.main?.target : nil,
                      provider: info(.codex), discovery: discovery, browser: browser,
                      active: active == .codex, interrupted: interrupted, cancelling: cancelled,
                      notice: notice(.codex), hostError: host?.problem?.message, attemptedSource: attemptedSource)
    }

    func select(_ action: ProviderSetup.Action, from review: ProviderSetup) {
        guard setup == review, review.offers(action) else { return }
        switch action {
        case .open: openSignIn()
        case .check:
            messages[.codex] = nil
            if host?.isReady == true, info(.codex)?.needsPackage == true {
                discover(again: true)
            } else {
                Task { await self.refresh() }
            }
        case .cancel: cancel()
        case .use(let choice): prepare(.codex, update: false, selection: choice)
        case .useCLI(let choice): prepare(.codex, update: false, selection: choice, source: .cli)
        }
    }

    private func info(_ provider: ChatHarness) -> NativeProviderInfo? {
        host?.snapshot?.providers.first { $0.id == provider.rawValue }
    }

    func status(_ provider: ChatHarness) -> ProviderStatus {
        guard let host, host.snapshot != nil else { return .checking }
        return host.isReady ? ProviderAccount(info(provider)).status : .unknown
    }

    func models(_ provider: ChatHarness) -> [String] {
        status(provider) == .connected ? ProviderAccount(info(provider)).models : []
    }

    func notice(_ provider: ChatHarness) -> String? { messages[provider] }

    func message(_ provider: ChatHarness) -> String? {
        notice(provider) ?? host?.problem?.message ?? info(provider)?.reason
    }

    func refresh() async {
        await host?.refresh()
        if active == nil && !signingOut && pendingSignOut == nil {
            messages.removeAll()
            interrupted = false
        }
    }

    private func reviewAccount() -> AccountReview? {
        guard !signingOut, active == nil, pendingSignOut == nil, refreshingUsage == nil,
              let host, host.isReady,
              let target = host.snapshot?.main?.target, let original = info(.codex),
              original.state == "connected", let source = original.accountSource, source != .cli || original.canUseCLI,
              let account = original.account, !account.isEmpty,
              let version = original.version, !version.isEmpty else { return nil }
        return AccountReview(target: target, account: account, version: version, source: source,
                             display: ProviderAccount(original).display)
    }

    func reviewSignOut() -> AccountReview? { reviewAccount() }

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
        }
    }

    private func matches(_ review: AccountReview) -> Bool {
        guard let host, host.isReady, review.target == host.snapshot?.main?.target,
              let current = info(.codex), current.version == review.version else { return false }
        return current.account == review.account && current.accountSource == review.source &&
            ProviderAccount(current).display == review.display
    }

    private func reconcileSignOut() {
        guard !signingOut, let pendingSignOut, let host, host.isReady else { return }
        let current = info(.codex)
        if pendingSignOut.target != host.snapshot?.main?.target ||
            (current?.account != nil && !matches(pendingSignOut)) {
            self.pendingSignOut = nil
            messages[.codex] = "The workspace or account changed. Check the current account before continuing."
        }
    }

    /// Only an explicit pending receipt permits checking the same request again.
    /// Never create a second operation to check an uncertain result.
    func signOut(_ review: AccountReview) async {
        guard !signingOut, active == nil, refreshingUsage == nil, let host, host.isReady else { return }
        if let pendingSignOut {
            guard review == pendingSignOut, host.snapshot?.main?.target == review.target else { return }
        } else {
            guard matches(review), info(.codex)?.state == "connected" else {
                messages[.codex] = "The workspace or account changed. Review the current account before signing out."
                return
            }
        }
        pendingUsage = nil
        usageFailure = nil
        signingOut = true
        defer { signingOut = false }
        messages[.codex] = review.disconnect ? "Disconnecting Codex…" : "Checking sign-out…"
        do {
            let response: NativeReceipt = try await host.request(review.disconnect ? "disconnect" : "sign_out",
                Request(target: review.target, provider: "codex", account: review.account), id: review.id)
            if response.status == "pending" {
                pendingSignOut = review
                messages[.codex] = review.disconnect
                    ? "Disconnect is pending. Check again before connecting another account."
                    : "Sign-out is pending. Check again before connecting another account."
                return
            }
            pendingSignOut = nil
            guard response.status == "saved", host.isReady, let current = info(.codex),
                  host.snapshot?.main?.target == review.target, current.account == nil, current.authSource == nil,
                  current.models.isEmpty, ["signed_out", "installed"].contains(current.state)
            else { throw NativeHostError.stale }
            attemptedSource = nil
            interrupted = false
            messages[.codex] = review.disconnect
                ? "Disconnected from Multplx. Your Codex CLI sign-in is unchanged."
                : "Signed out. Choose Connect to sign in again. Existing chats still require their original account."
        } catch {
            pendingSignOut = nil
            messages[.codex] = review.disconnect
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
                         source: ProviderSignIn = .workspace) {
        guard active == nil, !signingOut, refreshingUsage == nil, pendingSignOut == nil, let host, host.isReady,
              let target = host.snapshot?.main?.target,
              let original = info(provider) else { return }
        if update {
            guard original.version == "0.174.0", ["installed", "connected", "signed_out"].contains(original.state) else { return }
        }
        if update && original.state == "connected" && original.accountSource != .workspace { return }
        guard source != .cli || original.canUseCLI else { return }
        let acquire = update || original.needsPackage
        guard acquire ? provider == .codex : ["installed", "signed_out", "failed"].contains(original.state)
        else { return }
        pendingUsage = nil
        usageFailure = nil
        active = provider
        cancelled = false
        interrupted = false
        attemptedSource = source
        messages[provider] = nil
        preparation = Task { [self] in
            defer { preparation = nil }
            do {
                var candidate: ProviderCandidate?
                if acquire && !update {
                    await lookup?.value
                    guard !cancelled else { throw CancellationError() }
                    guard lookupTarget == target, host.isReady, host.snapshot?.main?.target == target,
                          original == info(provider) else { throw host.problem ?? NativeHostError.stale }
                    if case .detected(let found) = discovery { candidate = found }
                }
                let prompt = ProviderPrompt(provider: provider, acquire: acquire, update: update,
                                            candidate: candidate, lookupFailed: discovery == .failed)
                let choice: ProviderPrompt.Consent
                if let consent { choice = await consent(prompt) }
                else if selection == .choose { choice = await ProviderPrompt.pickPackage() }
                else if let selection { choice = selection }
                else { choice = await prompt.present() }
                guard !cancelled, choice != .cancel else { throw CancellationError() }
                guard source != .cli || !acquire || choice == .detected || choice == .download else {
                    throw NativeHostError.stale
                }
                guard host.isReady, host.snapshot?.main?.target == target, original == info(provider) else {
                    throw NativeHostError.stale
                }
                var download: URL?
                defer {
                    if let download { try? FileManager.default.removeItem(at: download.deletingLastPathComponent()) }
                }
                if acquire {
                    let path: String
                    var expectedVersion: String?
                    switch choice {
                    case .detected:
                        guard let candidate else { throw NativeHostError.stale }
                        path = candidate.path
                        expectedVersion = candidate.version
                    case .download:
                        messages[provider] = "Downloading and verifying Codex…"
                        downloading = true
                        defer { downloading = false }
                        let archive = try await ProviderDownload.codex.fetch()
                        download = archive
                        path = archive.path
                    case .existing(let url) where url.isFileURL: path = url.path
                    default: throw CancellationError()
                    }
                    guard !cancelled, host.snapshot?.main?.target == target, original == info(provider) else {
                        throw NativeHostError.stale
                    }
                    messages[provider] = "Verifying the provider package…"
                    let receipt: NativeReceipt = try await host.request("adopt_provider",
                        Request(target: target, provider: provider.rawValue, path: path, expectedVersion: expectedVersion))
                    guard receipt.status == "saved", info(provider)?.state == "installed",
                          download == nil || info(provider)?.version == ProviderDownload.version,
                          expectedVersion == nil || info(provider)?.version == expectedVersion else {
                        throw NativeHostError(code: "unconfirmed", message: "The Codex installation couldn’t be confirmed. Check the version and try again.")
                    }
                } else if choice != .connect { throw CancellationError() }
                guard !cancelled else { throw CancellationError() }
                guard host.isReady, host.snapshot?.main?.target == target, acquire || original == info(provider),
                      let installed = info(provider), let version = installed.version, !version.isEmpty,
                      installed.supportsCLILogin == original.supportsCLILogin,
                      source != .cli || installed.canUseCLI else { throw NativeHostError.stale }
                let id = UUID().uuidString
                messages[provider] = source == .cli ? "Checking your Codex CLI profile…" : "Checking the account and models…"
                let receipt = try await host.connect(installed, target: target, source: source,
                                                     priorAccount: original.account, id: id)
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
                let failure = (error as? NativeHostError)?.message ?? "Couldn’t verify the provider. Check the installation and try again."
                finish(cancelled || error is CancellationError ? "Connection cancelled." : failure)
                if acquire && !update && !cancelled && !(error is CancellationError) { discover(again: true) }
            }
        }
    }

    private func observeLogin() {
        guard let login else { return }
        guard let host, host.isReady, host.snapshot?.main?.target == login.target,
              let current = info(login.provider), current.version == login.version else {
            finish("The workspace or provider changed. Check the connection again.")
            return
        }
        if current.state != "connecting" {
            finish(status(login.provider) == .connected ? nil : current.reason ?? "Couldn’t verify the account and model list.")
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
        else { messages[active] = "Cancelling setup…" }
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
            finish(message)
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
