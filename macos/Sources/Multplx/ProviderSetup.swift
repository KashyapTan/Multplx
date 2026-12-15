import Foundation

extension NativeProviderInfo {
    var needsPackage: Bool { state == "missing" || (state == "failed" && version == nil) }
}

/// An action belongs to the workspace, package and login the user saw.
/// No provider credentials or authorization URLs enter the presentation.
struct ProviderSetup: Equatable {
    enum Action: Equatable {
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
    private(set) var primary: Option?
    private(set) var alternatives: [Option] = []
    private(set) var cancel: Option?
    private(set) var working = false

    func offers(_ action: Action) -> Bool {
        primary?.action == action || cancel?.action == action || alternatives.contains { $0.action == action }
    }

    static let privateGuidance = "Private sign-in uses this app’s current and future AGENTS.md preferences for the orchestrator and workers across projects."
    private static let terms = "Use your ChatGPT account. Plan limits and charges apply. " + privateGuidance
    private static let cliTerms = """
    Using your CLI profile lets the orchestrator and workers across projects follow your current and future Codex AGENTS.md. Private sign-in uses a separate app-only file. Edit it in Settings → User Preferences.

    Requires a personal ChatGPT workspace. Codex can refresh your sign-in and save new chats in Codex history. Multplx shows only its own chats. Plan limits and charges apply.
    """
    private static let installation = "Multplx verifies Codex and keeps a private copy for this workspace."
    private static let download = "Codex \(ProviderDownload.version) from OpenAI on GitHub (171 MB)."

    init(target: NativeTarget?, provider: NativeProviderInfo?, discovery: ProviderConnections.Discovery,
         browser: ProviderConnections.Browser?, active: Bool, interrupted: Bool, cancelling: Bool,
         notice: String?, hostError: String?, attemptedSource: ProviderSignIn?,
         harness: ChatHarness = .codex, blocked: Bool = false) {
        self.harness = harness
        title = "Checking " + harness.displayName + "…"
        self.target = target
        self.discovery = discovery
        version = provider?.version
        request = provider?.connectID
        reviewedAccount = provider?.account
        guard target != nil, let provider else {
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
        if harness != .codex {
            configureVendor(provider, active: active, cancelling: cancelling, notice: notice, attemptedSource: attemptedSource)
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
        if provider.needsPackage {
            guard discovery != .checking else {
                title = "Looking for Codex on this Mac…"
                working = true
                return
            }
            phase = .package
            detail = Self.installation + " " + Self.terms
            switch discovery {
            case .detected(let copy):
                title = notice ?? "Codex \(copy.version) detected"
                if provider.canUseCLI {
                    primary = Option("Use Codex CLI profile", .useCLI(.detected))
                    detail = Self.installation + "\n\n" + Self.cliTerms
                    alternatives.append(Option("Use a private sign-in", .use(.detected)))
                } else {
                    primary = Option("Use detected Codex \(copy.version)", .use(.detected))
                }
            case .missing: title = notice ?? "Choose Codex for this workspace"
            case .failed:
                title = notice ?? "Couldn’t check for a local copy"
                primary = Option("Retry detection", .check)
            case .checking: break
            }
            #if arch(arm64)
            if primary == nil {
                if provider.canUseCLI {
                    primary = Option("Download for private sign-in", .use(.download))
                    detail = Self.download + " " + Self.installation + "\n\n" + Self.cliTerms
                    alternatives.append(Option("Download for CLI profile", .useCLI(.download)))
                } else {
                    primary = Option("Download and Connect", .use(.download))
                    detail = Self.download + " " + detail
                }
            } else {
                alternatives.append(Option("Download \(ProviderDownload.version) and Connect (171 MB)", .use(.download)))
            }
            #endif
            let choose = Option("Choose Existing…", .use(.choose))
            if primary == nil { primary = choose } else { alternatives.append(choose) }
            return
        }
        let account = ProviderAccount(provider)
        if account.status == .connected {
            phase = .ready
            title = "Codex connected"
            detail = account.display
        } else if ["signed_out", "installed", "failed"].contains(provider.state) {
            phase = .account
            let retry = interrupted || provider.state == "failed"
            let installed = provider.version.map { "Codex \($0) in this workspace" } ?? "Codex is installed"
            title = notice ?? (retry ? provider.reason : nil) ?? (provider.state == "signed_out" ? "Signed out of Codex" : installed)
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
                    detail = "A private sign-in keeps your CLI profile separate.\n\n" + Self.cliTerms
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
        let name = harness == .claude ? "Claude Code" : "Cursor Agent"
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
        guard provider.needsPackage || ["installed", "signed_out", "failed"].contains(provider.state) else {
            phase = .unavailable
            title = provider.state == "connecting" ? "Sign-in in progress" : name + " unavailable"
            detail = notice ?? account.detail ?? "Check the connection again."
            primary = Option("Check again", .check)
            return
        }
        var choice = ProviderPrompt.Consent.connect
        var lines: [String] = []
        if provider.needsPackage {
            let build = harness == .claude ? ProviderCandidate.claudeVersion : ProviderCandidate.cursorVersion
            let size = harness == .claude ? "384 MB" : "619 MB"
            switch discovery {
            case .checking:
                working = true
                title = "Looking for " + name + " on this Mac…"
                return
            case .detected(let candidate):
                title = notice ?? "\(name) \(candidate.version) detected"
                choice = .detected
            case .missing, .failed:
                title = notice ?? (discovery == .failed ? "Couldn’t check for a local copy" : "Choose \(name) \(build)")
                choice = .choose
            }
            phase = .package
            let package = choice == .choose ? "\(name) \(build)" : "the package"
            lines.append("Multplx verifies \(package) and stores a private copy (\(size)).")
        } else {
            phase = .account
            title = notice ?? provider.reason ?? "\(name) in this workspace"
        }
        if harness == .cursor {
            lines.append("Cursor reuses this workspace’s private sign-in. On first use or if it expires, Cursor may open your browser. You’ll choose whether to allow plan charges after sign-in.")
            primary = Option(choice == .choose ? "Choose Cursor Agent…" : "Connect Cursor Agent", .use(choice))
        } else {
            let terms = "Personal Pro, Max or Ultra required. Keep extra usage off. Claude checks before each turn."
            if lines.isEmpty { lines.append(terms) } else { lines[0] += " " + terms }
        }
        if provider.canUseCLI {
            lines.append("The CLI can refresh your login and save chats in Claude history. Multplx shows only its own chats.")
            primary = Option(choice == .choose ? "Choose Claude Code…" : "Use Claude CLI profile", .useCLI(choice))
        }
        if provider.canUsePrivate && harness == .claude {
            lines.append("Private sign-in keeps history separate and may open your browser.")
            let option = Option(choice == .choose ? "Choose for private sign-in…" : "Use a private sign-in", .use(choice))
            if let existing = primary {
                if attemptedSource == .cli && provider.state == "failed" {
                    primary = option
                    alternatives.append(existing)
                } else {
                    alternatives.append(option)
                }
            } else { primary = option }
        }
        if choice == .detected {
            alternatives.append(Option(provider.canUseCLI ? "Choose another CLI…" : "Choose Existing…",
                                       provider.canUseCLI ? .useCLI(.choose) : .use(.choose)))
        } else if choice == .choose {
            alternatives.append(Option("Check again", .check))
        }
        detail = lines.joined(separator: "\n\n")
    }
}
