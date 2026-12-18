import Foundation

extension ChatHarness {
    var minimumRelease: String {
        switch self {
        case .codex: "0.174.0"
        case .claude: "2.1.332"
        case .cursor: "2026.10.01"
        }
    }

    var packageName: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .cursor: "Grok Build (Cursor)"
        }
    }
}

extension NativeProviderInfo {
    var needsPackage: Bool { state == "missing" || (state == "failed" && version == nil) }
    var canReplaceFailedPackage: Bool { state == "failed" && version != nil && account == nil }
    func reviewingPackage(_ recovery: ProviderConnections.Recovery?) -> Bool {
        needsPackage || (canReplaceFailedPackage && recovery?.replacing == version)
    }
}

/// An action belongs to the workspace, package and login the user saw.
/// No provider credentials or authorization URLs enter the presentation.
struct ProviderSetup: Equatable {
    enum Action: Equatable {
        case changePackage, keepPackage, differentClaudeAccount
        case review(ProviderCandidate)
        case use(ProviderPrompt.Consent)
        case useCLI(ProviderPrompt.Consent)
        case open, cancel, check, approvePlan, verifyAccount
    }
    struct Option: Equatable {
        let title: String
        let action: Action
        init(_ title: String, _ action: Action) { self.title = title; self.action = action }
    }
    enum Phase { case checking, package, account, signingIn, ready, unavailable }

    let harness: ChatHarness
    private let target: NativeTarget?
    private let version, request, reviewedAccount: String?
    private let discovery: ProviderConnections.Discovery
    private(set) var phase: Phase = .checking
    private(set) var title = "Checking Codex…"
    private(set) var detail = ""
    private(set) var diagnostics: [String] = []
    private(set) var skippedPackages: [String] = []
    private(set) var detectedVersion: String?
    private(set) var primary: Option?
    private(set) var alternatives: [Option] = []
    private(set) var cancel: Option?
    private(set) var working = false

    func offers(_ action: Action) -> Bool {
        primary?.action == action || cancel?.action == action || alternatives.contains { $0.action == action }
    }

    static let hookNotice = "Managed Codex hooks can run local commands for all agents, see prompts and tool activity, and change or block actions."
    static let privateGuidance = "Private sign-in uses this app’s current and future AGENTS.md for the orchestrator and workers across projects. " + hookNotice
    private static let terms = "Plan limits and charges apply. " + privateGuidance
    private static let cliTerms = """
    Reuse your CLI profile’s active ChatGPT sign-in and workspace. Organization policies, plan limits and charges apply. Codex can refresh your login and save chats in Codex history. Multplx shows only its own chats.

    Your CLI profile gives the orchestrator and workers across projects your current and future personal AGENTS.md. Private sign-in uses an app-only AGENTS.md in Settings → User Preferences.

    Managed Codex hooks and, for the CLI profile, trusted personal command hooks can run local commands for all agents, see prompts and tool activity, and change or block actions.
    """

    init(target: NativeTarget?, provider: NativeProviderInfo?, discovery: ProviderConnections.Discovery,
         browser: ProviderConnections.Browser?, active: Bool, interrupted: Bool, cancelling: Bool,
         notice: String?, hostError: String?, attemptedSource: ProviderSignIn?,
         harness: ChatHarness = .codex, blocked: Bool = false, recovery: ProviderConnections.Recovery? = nil) {
        self.harness = harness
        title = "Checking " + harness.displayName + "…"
        self.target = target
        self.discovery = discovery
        version = provider?.version
        request = provider?.connectID
        reviewedAccount = provider?.account
        guard let target, let provider else {
            if let hostError {
                phase = .unavailable
                title = "Workspace unavailable"
                detail = hostError
                primary = Option("Check again", .check)
            }
            return
        }
        if blocked {
            title = "Finish the current connection first."
            return
        }
        if ProviderAccount(provider).status == .verificationRequired {
            phase = .account
            title = "Verify your " + harness.displayName + " account"
            detail = notice ?? provider.reason ?? "Verify your original account or disconnect it in Settings."
            primary = Option("Verify", .verifyAccount)
            return
        }
        if !active, provider.reviewingPackage(recovery) {
            let issue = notice ?? (provider.state == "failed" ? provider.reason : nil)
            configurePackage(provider, notice: issue, recovery: recovery ?? .init(target: target))
            return
        }
        defer {
            if !active, phase == .account, provider.canReplaceFailedPackage {
                alternatives.append(Option("Try another version…", .changePackage))
            }
        }
        let failures = recovery?.accounts ?? [:]
        if !active, !failures.isEmpty || provider.state == "failed" {
            let build = provider.version.map { " " + $0 } ?? ""
            for source in [ProviderSignIn.cli, .workspace] {
                if let reason = failures[source] {
                    let method = source == .cli ? "CLI profile" : "Private sign-in"
                    let prefix = "\(harness.packageName)\(build) · \(method)"
                    let headline = notice ?? attemptedSource.flatMap { failures[$0] } ?? provider.reason
                    diagnostics.append(reason == headline ? prefix : prefix + " — " + reason)
                }
            }
            if diagnostics.isEmpty { diagnostics.append(harness.packageName + build) }
        }
        if harness != .codex {
            let issue = active ? notice : notice ?? attemptedSource.flatMap { failures[$0] }
            configureVendor(provider, active: active, cancelling: cancelling, notice: issue, attemptedSource: attemptedSource)
            return
        }
        if active {
            phase = .signingIn
            title = notice ?? "Preparing Codex…"
            working = browser == nil || browser == .waiting
            if cancelling { return }
            cancel = Option(browser == nil && request == nil ? "Cancel setup" : "Cancel sign-in", .cancel)
            if let browser {
                primary = Option(browser == .ready ? "Open auth.openai.com" : "Open again", .open)
                if browser == .waiting { detail = "Complete sign-in at auth.openai.com." }
            }
            return
        }
        let account = ProviderAccount(provider)
        if account.status == .connected {
            phase = .ready
            title = provider.approvalWarning == nil ? "Codex connected" : "Codex signed in · Limited"
            detail = [account.display, provider.approvalWarning].compactMap { $0 }.joined(separator: "\n")
        } else if ["signed_out", "installed", "failed"].contains(provider.state) {
            phase = .account
            let retry = interrupted || provider.state == "failed" || !failures.isEmpty
            let installed = provider.version.map { "Codex \($0) in this workspace" } ?? "Codex is installed"
            let reason = attemptedSource.flatMap { failures[$0] } ?? provider.reason
            title = notice ?? (retry ? reason : nil) ?? (provider.state == "signed_out" ? "Signed out of Codex" : installed)
            detail = "Check your account and models. " + Self.terms
            primary = Option(retry ? "Start again" : "Connect Codex", .use(.connect))
            if attemptedSource == .cli && retry && !provider.canUseCLI {
                primary = Option("Use a private sign-in", .use(.connect))
            }
            if provider.canUseCLI {
                let privateLogin = Option("Use a private sign-in", .use(.connect))
                let check = Option("Use Codex CLI profile", .useCLI(.connect))
                detail = Self.cliTerms
                if retry {
                    if attemptedSource != .workspace { primary = privateLogin }
                    alternatives = [check]
                } else {
                    primary = check
                    alternatives = [privateLogin]
                }
            }
        } else {
            phase = .unavailable
            title = provider.state == "connecting" ? "Sign-in already in progress" : "Codex unavailable"
            detail = notice ?? account.detail ?? "Check the workspace and try again."
            primary = Option("Check again", .check)
        }
    }

    private mutating func configureVendor(_ provider: NativeProviderInfo, active: Bool, cancelling: Bool,
                                          notice: String?, attemptedSource: ProviderSignIn?) {
        let name = harness.packageName
        guard provider.supportsSetup, !["unavailable", "changed"].contains(provider.state) else {
            phase = .unavailable
            title = name + " unavailable"
            detail = provider.reason ?? "This build can’t verify this provider."
            return
        }
        if active {
            phase = .signingIn
            working = true
            title = notice ?? "Checking " + name + "…"
            if !cancelling { cancel = Option("Stop setup", .cancel) }
            if attemptedSource == .workspace, request != nil {
                detail = "Complete sign-in in your browser if prompted. Stopping here won’t close the browser."
            }
            return
        }
        let account = ProviderAccount(provider)
        if account.status == .planReview {
            phase = .account
            title = "Cursor signed in · " + account.display
            detail = [notice, ProviderAccount.cursorTerms].compactMap { $0 }.joined(separator: "\n")
            primary = Option("Use my Cursor plan", .approvePlan)
            return
        }
        if account.status == .connected {
            phase = .ready
            title = name + " connected"
            detail = account.display
            return
        }
        guard ["installed", "signed_out", "failed"].contains(provider.state) else {
            phase = .unavailable
            title = provider.state == "connecting" ? "Sign-in in progress" : name + " unavailable"
            detail = notice ?? account.detail ?? "Check the connection again."
            primary = Option("Check again", .check)
            return
        }
        phase = .account
        title = notice ?? provider.reason ?? "\(name) in this workspace"
        if provider.canSwitchClaudeAccount {
            primary = Option("Use a different Claude account", .differentClaudeAccount)
            detail = ProviderAccount.claudeTerms + "\n\nClaude may open your browser to change only this workspace’s private sign-in. Your CLI profile stays separate. Stopping setup won’t undo a sign-in completed in the browser."
            if provider.canUseCLI {
                alternatives.append(Option("Use Claude CLI profile", .useCLI(.connect)))
                detail += "\n\n" + Self.claudeProfile
            }
            return
        }
        configureSignIn(provider, choice: .connect, preferPrivate: attemptedSource == .cli && provider.state == "failed")
    }

    private mutating func configurePackage(_ provider: NativeProviderInfo, notice: String?,
                                           recovery: ProviderConnections.Recovery) {
        let name = harness.packageName
        guard discovery != .checking else {
            title = "Looking for " + name + " on this Mac…"
            working = true
            return
        }
        phase = .package
        let scan = discovery.scan
        let selected = recovery.selection(in: scan)
        let rejected = scan?.rejected ?? []
        if selected == nil {
            diagnostics = rejected.map { $0.explanation(for: harness) }
        } else {
            skippedPackages = rejected.map { $0.explanation(for: harness, skipped: true) }
        }
        for copy in scan?.copies ?? [] {
            if let failure = recovery.rejected[copy] {
                let issue = copy.label + " — " + failure
                if selected == nil || selected == copy { diagnostics.append(issue) }
                else { skippedPackages.append(issue) }
            }
        }
        let choice: ProviderPrompt.Consent
        let download = ProviderDownload.version(for: harness)
        let size = harness == .codex ? "176 MB" : (harness == .claude ? "333 MB" : "170 MB")
        let publisher = harness == .codex ? "OpenAI on GitHub" : (harness == .claude ? "Anthropic" : "Cursor")
        if let selected {
            detectedVersion = selected.build
            title = selected.build.map { "\(name) \($0) detected" } ?? "\(name) detected · Version checked on connection"
            choice = .detected
        } else {
            title = discovery == .failed ? "Couldn’t check for a local copy" : "Choose \(name) for this workspace"
            #if arch(arm64)
            choice = .download
            #else
            choice = .choose
            #endif
        }
        if let notice, !recovery.rejected.values.contains(notice) {
            diagnostics.insert(notice, at: 0)
        }
        let preferPrivate = scan?.cliProfile == false || (scan?.cliProfile == nil && selected == nil)
        configureSignIn(provider, choice: choice, preferPrivate: preferPrivate, selected: selected)
        let installation: String
        if let installed = recovery.replacing {
            installation = "Connecting replaces \(name) \(installed) in this workspace. Saved sessions or active work can prevent replacement."
            alternatives.append(Option("Keep \(installed)", .keepPackage))
        } else {
            installation = "Multplx verifies \(name) and keeps a private copy for this workspace."
        }
        let origin = choice == .download ? "\(download) from \(publisher) (\(size)). " : ""
        let profile = provider.canUseCLI && scan?.cliProfile == true ? " CLI profile found." : ""
        detail = origin + installation + profile + "\n\n" + detail
        let copies = scan?.copies ?? []
        for (index, copy) in copies.enumerated() where copy != selected {
            let duplicate = copies.contains { $0 != copy && $0.label == copy.label }
            let label = duplicate ? "\(copy.label) (\(index + 1))" : copy.label
            alternatives.append(Option("Review " + label, .review(copy)))
        }
        #if arch(arm64)
        if selected != nil {
            if provider.canUsePrivate {
                alternatives.append(Option("Download \(download) for private sign-in (\(size))", .use(.download)))
            } else if provider.canUseCLI {
                alternatives.append(Option("Download \(download) for CLI profile (\(size))", .useCLI(.download)))
            }
        }
        #endif
        if harness == .cursor, choice != .download {
            detail += " Checking a new release may download about 170 MB from Cursor."
        }
        if choice != .choose {
            if provider.canUseCLI && provider.canUsePrivate {
                alternatives.append(Option("Choose for CLI profile…", .useCLI(.choose)))
            }
            alternatives.append(Option(provider.canUseCLI && provider.canUsePrivate ? "Choose for private sign-in…" : "Choose Existing…",
                                       provider.canUsePrivate ? .use(.choose) : .useCLI(.choose)))
        }
        if discovery == .failed || !diagnostics.isEmpty || harness != .codex {
            alternatives.append(Option("Check again", .check))
        }
    }

    private static let claudeProfile = "Reuse your Claude CLI sign-in. Claude can refresh your login and save chats in Claude history. Multplx shows only its own chats."

    private mutating func configureSignIn(_ provider: NativeProviderInfo, choice: ProviderPrompt.Consent,
                                          preferPrivate: Bool, selected: ProviderCandidate? = nil) {
        let name = harness.displayName
        switch harness {
        case .codex:
            detail = provider.canUseCLI ? Self.cliTerms : Self.terms
        case .cursor:
            detail = "Cursor Agent reuses this workspace’s private sign-in. On first use or if it expires, Cursor may open your browser. You’ll choose whether to allow plan charges after sign-in."
        case .claude:
            detail = ProviderAccount.claudeTerms
            if provider.canUseCLI {
                detail += "\n\n" + Self.claudeProfile
            }
            if provider.canUsePrivate { detail += " Private sign-in keeps history separate and may open your browser." }
        }
        var options: [Option] = []
        if provider.canUseCLI {
            let label = switch choice {
            case .download: "Download for CLI profile"
            case .choose: "Choose for CLI profile…"
            default: "Use \(name) CLI profile"
            }
            options.append(Option(label, .useCLI(choice)))
        }
        if provider.canUsePrivate {
            let label = switch choice {
            case .download: provider.canUseCLI ? "Download for private sign-in" : "Download and Connect"
            case .choose: "Choose Existing…"
            case .detected where harness == .codex && !provider.canUseCLI:
                "Use detected Codex " + (selected?.version ?? "")
            default: harness == .cursor ? "Connect Cursor Agent" : "Use a private sign-in"
            }
            options.append(Option(label, .use(choice)))
        }
        if preferPrivate { options.reverse() }
        primary = options.first
        alternatives = Array(options.dropFirst())
    }
}
