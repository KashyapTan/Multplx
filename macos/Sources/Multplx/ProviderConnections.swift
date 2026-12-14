import AppKit
import Combine

@MainActor final class ProviderConnections: ObservableObject {
    enum Consent: Equatable { case cancel, connect, download, existing(URL) }

    private struct Request: Encodable, Sendable {
        let target: NativeTarget
        let provider: String
        var path: String?
        var connectID: String?
        var account: String?
    }

    struct AccountReview: Identifiable, Equatable {
        let id = UUID().uuidString
        fileprivate let target: NativeTarget
        fileprivate let account: String
        fileprivate let version: String
        let display: String
    }

    private struct Login {
        let target: NativeTarget
        let provider: ChatHarness
        let id: String
        let version: String
        var openedBrowser = false
    }

    @Published private(set) var refreshingUsage: ChatHarness?
    @Published private var usageFailure: String?
    private var pendingUsage: AccountReview?
    @Published private(set) var signingOut = false
    @Published private(set) var pendingSignOut: AccountReview?
    @Published private(set) var active: ChatHarness?
    @Published private var messages: [ChatHarness: String] = [:]
    private weak var host: NativeHostStore?
    private let consent: @MainActor (ChatHarness, Bool, Bool) async -> Consent
    private let open: @MainActor (URL) -> Bool
    private let loginTimeout: Duration
    private var preparation: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var login: Login?
    private var cancelled = false

    init(loginTimeout: Duration = .seconds(300),
         consent: (@MainActor (ChatHarness, Bool, Bool) async -> Consent)? = nil,
         open: @escaping @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.loginTimeout = loginTimeout
        self.consent = consent ?? Self.prompt
        self.open = open
    }

    func bind(host: NativeHostStore) {
        guard self.host == nil else { return }
        self.host = host
        host.addObserver { [weak self] _ in
            self?.objectWillChange.send()
            self?.observeLogin()
            self?.reconcileSignOut()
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

    func message(_ provider: ChatHarness) -> String? {
        messages[provider] ?? host?.problem?.message ?? info(provider)?.reason
    }

    func refresh() async {
        await host?.refresh()
        if active == nil && !signingOut && pendingSignOut == nil { messages.removeAll() }
    }

    private func reviewAccount() -> AccountReview? {
        guard !signingOut, active == nil, pendingSignOut == nil, refreshingUsage == nil,
              let host, host.isReady,
              let target = host.snapshot?.main?.target, let original = info(.codex),
              original.state == "connected", let account = original.account, !account.isEmpty,
              let version = original.version, !version.isEmpty else { return nil }
        return AccountReview(target: target, account: account, version: version,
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
        return current.account == review.account && ProviderAccount(current).display == review.display
    }

    private func reconcileSignOut() {
        guard !signingOut, let pendingSignOut, let host, host.isReady else { return }
        if pendingSignOut.target != host.snapshot?.main?.target ||
           info(.codex)?.account.map({ $0 != pendingSignOut.account }) == true {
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
        messages[.codex] = "Checking sign-out…"
        do {
            let response: NativeReceipt = try await host.request("sign_out",
                Request(target: review.target, provider: "codex", account: review.account), id: review.id)
            if response.status == "pending" {
                pendingSignOut = review
                messages[.codex] = "Sign-out is pending. Check again before connecting another account."
                return
            }
            pendingSignOut = nil
            guard response.status == "saved", host.isReady, let current = info(.codex),
                  current.account == nil, current.models.isEmpty, ["signed_out", "installed"].contains(current.state)
            else { throw NativeHostError.stale }
            messages[.codex] = "Signed out. Choose Connect to sign in again. Existing chats still require their original account."
        } catch {
            pendingSignOut = nil
            messages[.codex] = "Sign-out couldn’t be confirmed. Check the current account and finish any active work before trying again."
        }
    }

    private static func prompt(_ provider: ChatHarness, acquire: Bool, update: Bool) async -> Consent {
        guard let window = NSApp.keyWindow else { return .cancel }
        let alert = NSAlert()
        alert.messageText = update ? "Update Codex and reconnect?" : "Connect \(provider.displayName)?"
        let intro = acquire
            ? "Download Codex \(ProviderDownload.version) for Apple silicon (171 MB) from OpenAI’s GitHub release or select an existing copy. Multplx verifies and stores it privately. "
            : ""
        let replacement = update ? "This replaces the private copy after workspace checks. Saved sessions may need recovery. " : ""
        alert.informativeText = intro + replacement + "Multplx will check the account and available models. If sign-in is needed, it opens in your browser. Your provider’s usage limits and charges apply."
        if acquire {
            #if arch(arm64)
            alert.addButton(withTitle: "Download and Connect")
            #endif
            alert.addButton(withTitle: "Choose Existing…")
        } else {
            alert.addButton(withTitle: "Connect")
        }
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        let response = await alert.beginSheetModal(for: window)
        guard acquire else { return response == .alertFirstButtonReturn ? .connect : .cancel }
        #if arch(arm64)
        if response == .alertFirstButtonReturn { return .download }
        guard response == .alertSecondButtonReturn else { return .cancel }
        #else
        guard response == .alertFirstButtonReturn else { return .cancel }
        #endif
        let panel = NSOpenPanel()
        panel.title = "Choose Codex"
        panel.message = "Select an official macOS release archive or the codex executable inside its package. Multplx checks the package before connecting."
        panel.prompt = "Verify and Connect"
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return .cancel }
        return .existing(url)
    }

    func connect(_ provider: ChatHarness) {
        prepare(provider, update: false)
    }

    func updateCodex() {
        prepare(.codex, update: true)
    }

    private func prepare(_ provider: ChatHarness, update: Bool) {
        guard active == nil, !signingOut, refreshingUsage == nil, pendingSignOut == nil, let host, host.isReady,
              let target = host.snapshot?.main?.target,
              let original = info(provider) else { return }
        if update {
            guard original.version == "0.174.0", ["installed", "connected", "signed_out"].contains(original.state) else { return }
        }
        let acquire = update || original.state == "missing" || (original.state == "failed" && original.version == nil)
        guard acquire ? provider == .codex : ["installed", "signed_out", "failed"].contains(original.state)
        else { return }
        pendingUsage = nil
        usageFailure = nil
        active = provider
        cancelled = false
        messages[provider] = nil
        preparation = Task { [self] in
            defer { preparation = nil }
            do {
                let choice = await consent(provider, acquire, update)
                guard !cancelled, choice != .cancel else { throw CancellationError() }
                var download: URL?
                defer {
                    if let download { try? FileManager.default.removeItem(at: download.deletingLastPathComponent()) }
                }
                if acquire {
                    let path: URL
                    switch choice {
                    case .download:
                        messages[provider] = "Downloading and verifying Codex…"
                        path = try await ProviderDownload.codex.fetch()
                        download = path
                    case .existing(let url) where url.isFileURL: path = url
                    default: throw CancellationError()
                    }
                    guard !cancelled, host.snapshot?.main?.target == target, original == info(provider) else {
                        throw NativeHostError.stale
                    }
                    messages[provider] = "Verifying the provider package…"
                    let receipt: NativeReceipt = try await host.request("adopt_provider",
                        Request(target: target, provider: provider.rawValue, path: path.path))
                    guard receipt.status == "saved", info(provider)?.state == "installed",
                          download == nil || info(provider)?.version == ProviderDownload.version else {
                        throw NativeHostError.stale
                    }
                }
                guard !cancelled else { throw CancellationError() }
                guard host.isReady, host.snapshot?.main?.target == target, acquire || original == info(provider),
                      let version = info(provider)?.version, !version.isEmpty else { throw NativeHostError.stale }
                let id = UUID().uuidString
                messages[provider] = "Checking the account and models…"
                let receipt: NativeReceipt = try await host.request("connect",
                    Request(target: target, provider: provider.rawValue), id: id)
                guard receipt.status == "saved", receipt.id == id else { throw NativeHostError.stale }
                login = Login(target: target, provider: provider, id: id, version: version)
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
        guard !login.openedBrowser, let raw = current.loginURL else { return }
        self.login?.openedBrowser = true
        guard let url = ProviderAccount.authorizationURL(raw, provider: login.provider), open(url) else {
            endLogin("Couldn’t open a verified sign-in page. Check the provider and try again.")
            return
        }
        messages[login.provider] = "Complete sign-in in your browser."
    }

    func cancel() {
        guard active != nil else { return }
        cancelled = true
        if login != nil { endLogin("Connection cancelled.") }
        else { preparation?.cancel() }
    }

    private func endLogin(_ message: String) {
        guard let login else { return }
        self.login = nil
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
        if let active { messages[active] = message }
        active = nil
    }
}
