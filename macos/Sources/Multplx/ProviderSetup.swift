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
    private(set) var profileDetails: String?
    private(set) var detectedPackage: ProviderCandidate?
    var detectedVersion: String? { detectedPackage?.build }
    private(set) var primary: Option?
    private(set) var alternateSignIn: Option?
    private(set) var alternatives: [Option] = []
    private(set) var cancel: Option?
    private(set) var working = false
    private var offersCLI = false
    var menuOptions: [Option] { alternatives.filter { $0.action != .check } }
    var rescan: Option? { alternatives.first { $0.action == .check } }
    var usesOptionsMenu: Bool { !menuOptions.isEmpty }

    func offers(_ action: Action) -> Bool {
        primary?.action == action || alternateSignIn?.action == action || cancel?.action == action ||
            alternatives.contains { $0.action == action }
    }

    static let hookNotice = "Managed Codex hooks can run local commands for all agents, see prompts and tool activity, and change or block actions."
    static let privateGuidance = "Private sign-in uses this app’s current and future AGENTS.md for the orchestrator and workers across projects. " + hookNotice
    private static let terms = "Plan limits and charges apply. " + privateGuidance
    private static let cliTerms = """
    With your CLI profile, Codex uses your ChatGPT login and active workspace. It may refresh your login and save chats in Codex history. Multplx shows only its own chats. Organization policies, plan limits and charges apply.

    The orchestrator and workers across projects share your current and future personal AGENTS.md. Private sign-in uses the app-only file in User Preferences. Managed Codex hooks and the CLI profile’s trusted personal command hooks can run local commands for all agents, see prompts and tool activity, and change or block actions.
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
            detail = notice ?? provider.reason ?? "Check your original account and profile, then choose Verify. To change accounts, disconnect in Models & accounts."
            primary = Option("Verify", .verifyAccount)
            return
        }
        // A profile hint is not proof of a login. The host checks credentials
        // and policy only after the user selects the reviewed action.
        let profile = provider.reviewingPackage(recovery) ? discovery.scan?.cliProfile ?? provider.cliProfile : provider.cliProfile
        offersCLI = provider.canUseCLI && (!provider.canUsePrivate || profile != false)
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
            title = provider.approvalWarning == nil ? "Codex connected" : "Codex signed in · Approval limits"
            detail = [account.display, provider.approvalWarning].compactMap { $0 }.joined(separator: "\n")
        } else if ["signed_out", "installed", "failed"].contains(provider.state) {
            phase = .account
            let retry = interrupted || provider.state == "failed" || !failures.isEmpty
            let installed = provider.version.map { "Codex \($0) in this workspace" } ?? "Codex is installed"
            let reason = attemptedSource.flatMap { failures[$0] } ?? provider.reason
            title = notice ?? (retry ? reason : nil) ?? (provider.state == "signed_out" ? "Signed out of Codex" : installed)
            configureSignIn(provider, choice: .connect, preferPrivate: retry || provider.state == "signed_out")
            if !offersCLI && interrupted && attemptedSource == .workspace {
                primary = Option("Start again", .use(.connect))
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
                detail = "Follow any browser prompts. Stopping setup leaves the browser open."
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
            if offersCLI {
                alternateSignIn = Option("Use Claude CLI profile", .useCLI(.connect))
                detail += "\n\nIf you choose “Use Claude CLI profile”, Claude may refresh your CLI login and save chats in Claude history."
            }
            return
        }
        configureSignIn(provider, choice: .connect, preferPrivate: provider.state == "signed_out" ||
                        (attemptedSource != nil && (provider.state == "failed" || notice != nil)))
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
            detectedPackage = selected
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
        configureSignIn(provider, choice: choice, preferPrivate: !offersCLI)
        let installation: String
        if let installed = recovery.replacing {
            installation = "Connecting replaces \(name) \(installed) in this workspace. Saved sessions or active work can prevent replacement."
            alternatives.append(Option("Keep \(installed)", .keepPackage))
        } else {
            installation = "Multplx verifies \(name) and keeps a private copy of the CLI for this workspace."
        }
        let origin = choice == .download ? "Downloads \(download) from \(publisher) (\(size)). " : ""
        detail = origin + installation + "\n\n" + detail
        let copies = scan?.copies ?? []
        for (index, copy) in copies.enumerated() where copy != selected {
            let duplicate = copies.contains { $0 != copy && $0.label == copy.label }
            let label = duplicate ? "\(copy.label) (\(index + 1))" : copy.label
            alternatives.append(Option("Review " + label, .review(copy)))
        }
        #if arch(arm64)
        if selected != nil {
            if provider.canUsePrivate {
                let label = offersCLI ? "Download \(download) for separate sign-in" : "Download \(download)"
                alternatives.append(Option(label + " (\(size))", .use(.download)))
            } else if offersCLI {
                alternatives.append(Option("Download \(download) for CLI profile (\(size))", .useCLI(.download)))
            }
        }
        #endif
        if harness == .cursor, choice != .download {
            detail += " Checking a new release may download about 170 MB from Cursor."
        }
        if offersCLI && provider.canUsePrivate {
            alternatives.append(Option("Choose for CLI profile…", .useCLI(.choose)))
        }
        alternatives.append(Option(offersCLI && provider.canUsePrivate ? "Choose for private sign-in…" : "Choose Existing…",
                                   provider.canUsePrivate ? .use(.choose) : .useCLI(.choose)))
        alternatives.append(Option("Check again", .check))
    }

    private static let claudeProfile = "With your CLI profile, Claude may refresh your login and save chats in Claude history. Multplx shows only its own chats. Private sign-in keeps history separate."

    private mutating func configureSignIn(_ provider: NativeProviderInfo, choice: ProviderPrompt.Consent,
                                          preferPrivate: Bool) {
        let name = harness.displayName
        switch harness {
        case .codex:
            detail = offersCLI ? Self.cliTerms : "Sign in with ChatGPT. " + Self.terms
            if offersCLI {
                profileDetails = "Multplx keeps supported shell environment filters and skips custom environment values. It manages its own agents and disables native subagents and optional CLI extensions. Choose skills and MCP servers separately in Tool library."
            }
        case .claude:
            detail = ProviderAccount.claudeTerms + "\n\n" + (offersCLI ? Self.claudeProfile :
                "Claude checks this workspace’s private sign-in and may open your browser.")
        case .cursor:
            detail = "Cursor Agent reuses this workspace’s private sign-in and leaves your CLI login alone. If the sign-in is missing or expires, your browser opens. After sign-in, choose whether to allow plan charges."
        }
        // A manual file selection is available only from More options,
        // even if this architecture cannot download a provider.
        guard choice != .choose else { return }
        let signIn = switch choice {
        case .download: "Download and Connect"
        default: harness == .cursor ? "Continue with Cursor" : "Sign in to " + name
        }
        if offersCLI && (!preferPrivate || !provider.canUsePrivate) {
            primary = Option(choice == .download ? "Download and use profile" : "Use \(name) profile", .useCLI(choice))
            if provider.canUsePrivate {
                alternateSignIn = Option(choice == .download ? "Download and sign in privately" : "Use a separate account", .use(choice))
            }
        } else if offersCLI {
            let alternate = "Check \(name) CLI profile"
            alternateSignIn = Option(alternate, .useCLI(choice))
            primary = Option("Sign in privately", .use(choice))
            detail = "Private sign-in keeps your login and chats separate and may open your browser.\n\n" + detail
        } else {
            primary = Option(signIn, .use(choice))
        }
    }
}
