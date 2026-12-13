import Combine
import Foundation

@MainActor final class ProviderConnections: ObservableObject {
    enum PiProvider: String {
        case chatGPT = "openai-codex"
        case google = "google-ai-ultra"
    }

    @Published private(set) var active: ChatHarness?
    @Published private var accounts: [ChatHarness: ProviderAccount] = [:]
    @Published private var messages: [ChatHarness: String] = [:]
    private let environment: [String: String]?
    private let loginTimeout: Duration
    private var operation: Task<Void, Never>?
    private var revisions: [ChatHarness: UUID] = [:]

    init(environment: [String: String] = PortfolioRuntime.environment, loginTimeout: Duration = .seconds(300)) {
        var env = environment
        env["NO_COLOR"] = "1"
        env["LC_ALL"] = "C"
        env["NO_OPEN_BROWSER"] = nil
        env["BROWSER"] = nil
        self.environment = env
        self.loginTimeout = loginTimeout
    }

    // Previews and UI tests cannot run account commands, including after a click.
    init(statuses: [ChatHarness: ProviderStatus], models: [ChatHarness: [String]]) {
        environment = nil
        loginTimeout = .zero
        for provider in ChatHarness.allCases {
            accounts[provider] = ProviderAccount(status: statuses[provider] ?? .missing, models: models[provider] ?? [])
        }
    }

    deinit { operation?.cancel() }

    func status(_ provider: ChatHarness) -> ProviderStatus { accounts[provider]?.status ?? .checking }
    func models(_ provider: ChatHarness) -> [String] { accounts[provider]?.models ?? [] }
    func message(_ provider: ChatHarness) -> String? { messages[provider] ?? accounts[provider]?.detail }

    func refresh() async {
        guard let environment, !Task.isCancelled else { return }
        // A view can refresh on returning from the browser. An older read must
        // never replace the result of a sign-in or a more recent refresh.
        let revision = UUID()
        await withTaskGroup(of: (ChatHarness, ProviderAccount).self) { group in
            for provider in ChatHarness.allCases where provider != active {
                revisions[provider] = revision
                group.addTask { (provider, await ProviderAccount.inspect(provider, environment: environment)) }
            }
            for await (provider, account) in group {
                guard !Task.isCancelled, revisions[provider] == revision else { continue }
                messages[provider] = nil
                accounts[provider] = account
            }
        }
    }

    private static func brewArguments(_ provider: ChatHarness) -> [String] {
        switch provider {
        case .codex: ["install", "--cask", "codex"]
        case .claude: ["install", "--cask", "claude-code"]
        case .cursor: ["install", "--cask", "cursor-cli"]
        case .pi: ["install", "pi-coding-agent"]
        }
    }

    static func installDescription(_ provider: ChatHarness) -> String {
        let command = (["brew"] + brewArguments(provider)).joined(separator: " ")
        return "Homebrew will install the CLI and its required dependencies using “\(command)”. You can sign in after installation."
    }

    func needsHomebrew(_ provider: ChatHarness) -> Bool {
        guard let environment, status(provider) == .missing else { return false }
        return ChatRuntime.findExecutable("brew", environment: environment) == nil
    }

    /// Called only after the user confirms the displayed Homebrew package.
    func install(_ provider: ChatHarness) {
        guard let environment, active == nil, status(provider) == .missing else { return }
        guard let brew = ChatRuntime.findExecutable("brew", environment: environment) else {
            messages[provider] = "Install Homebrew with its macOS installer, then check again."
            return
        }
        let arguments = Self.brewArguments(provider)
        begin(provider, progress: "Installing with Homebrew…") {
            guard ChatRuntime.harnessExecutable(provider, environment: environment) == nil else { return nil }
            var installEnvironment = environment
            installEnvironment["HOMEBREW_NO_INSTALL_UPGRADE"] = "1"
            installEnvironment["HOMEBREW_NO_INSTALL_CLEANUP"] = "1"
            let result = try await WorkspaceCommand.run(brew, arguments, environment: installEnvironment,
                timeout: .seconds(600), timeoutMessage: "Installation timed out. Check again before retrying.")
            if result.status != 0 {
                return "Homebrew couldn’t install \(provider.displayName). Check your network and Homebrew setup, then retry."
            }
            guard ChatRuntime.harnessExecutable(provider, environment: environment) != nil else {
                return "Installation finished, but the CLI isn’t on the app’s search path. Reopen Multplx and check again."
            }
            return nil
        }
    }

    func signIn(_ provider: ChatHarness, piProvider: PiProvider = .chatGPT) {
        guard let environment, active == nil, ![.checking, .missing].contains(status(provider)) else { return }
        let arguments: [String] = switch provider {
        case .codex, .cursor: ["login"]
        case .claude: ["auth", "login"]
        case .pi: ["auth", "login", piProvider.rawValue]
        }
        let timeout = loginTimeout
        begin(provider, progress: "Complete sign-in in your browser…", signingIn: true) {
            guard let cli = ChatRuntime.harnessExecutable(provider, environment: environment) else {
                return "The CLI is no longer available. Check again or reinstall it."
            }
            let status = try await WorkspaceCommand.browserLogin(cli, arguments, environment: environment, timeout: timeout)
            guard status == 0 else {
                return "Sign-in didn’t finish. Check your browser or update \(provider.displayName), then try again."
            }
            return nil
        }
    }

    private func begin(_ provider: ChatHarness, progress: String, signingIn: Bool = false,
                       action: @escaping @MainActor () async throws -> String?) {
        guard let environment else { return }
        active = provider
        revisions[provider] = nil
        messages[provider] = progress
        operation = Task { [weak self] in
            defer {
                self?.operation = nil
                self?.active = nil
            }
            let errorMessage: String?
            do {
                try Task.checkCancellation()
                errorMessage = try await action()
            } catch let error as WorkspaceFailure {
                errorMessage = error.errorDescription
            } catch {
                errorMessage = "Couldn’t start the command. Check your installation and retry."
            }
            guard !Task.isCancelled else { return }
            self?.messages[provider] = "Checking \(provider.displayName)…"
            let account = await ProviderAccount.inspect(provider, environment: environment)
            guard !Task.isCancelled else { return }
            self?.accounts[provider] = account
            if signingIn, account.status == .signedOut, errorMessage == nil {
                self?.messages[provider] = "The CLI still reports no account. Finish sign-in and check again."
            } else {
                self?.messages[provider] = errorMessage
            }
        }
    }

    func cancel() {
        guard let active else { return }
        operation?.cancel()
        messages[active] = "Cancelled. Check again to see any changes."
    }
}
