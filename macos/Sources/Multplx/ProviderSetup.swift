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
        case .cursor: "Cursor Agent"
        }
    }

    var installGuide: URL? {
        switch self {
        case .codex: URL(string: "https://developers.openai.com/codex/cli/")
        case .claude: URL(string: "https://code.claude.com/docs/en/setup")
        case .cursor: URL(string: "https://cursor.com/install")
        }
    }

    var cask: String {
        switch self {
        case .codex: "codex"
        case .claude: "claude-code"
        case .cursor: "cursor-cli"
        }
    }
}

enum ProviderBlock: String {
    case installationChanged = "installation_changed"
    case installationUnverified = "installation_unverified"
    case workspaceChanged = "workspace_changed"
    case workspaceUnverified = "workspace_unverified"
    case recoveryRunning = "recovery_running"
    case restoreSession = "restore_session"
    case authenticationExpired = "authentication_expired"
    case accountChanged = "account_changed"
    case accountVerification = "account_verification"
    case profileMigration = "profile_migration"
    case usageLimit = "usage_limit"
    case planConsent = "plan_consent"
    case providerPolicy = "provider_policy"
    case signedOut = "signed_out"
    case providerUnavailable = "provider_unavailable"
    case installationMissing = "installation_missing"
    case verificationFailed = "verification_failed"
    case connectionRequired = "connection_required"
    case connecting

    var installationHold: Bool {
        switch self {
        case .installationChanged, .installationUnverified, .workspaceChanged, .workspaceUnverified, .recoveryRunning, .restoreSession: true
        default: false
        }
    }
}

extension NativeProviderInfo {
    var executionHold: ProviderBlock? {
        guard executionBlocked, let executionBlockReason else { return nil }
        return ProviderBlock(rawValue: executionBlockReason)
    }
    var needsPackage: Bool {
        executionHold != .restoreSession &&
            (["missing", "changed"].contains(state) || (state == "failed" && version == nil))
    }
    var canChoosePackage: Bool { canUseCLI && (needsPackage || (canPreview && account == nil)) }
}

/// Equality binds every action to the exact workspace, installation, login and
/// account preview the person reviewed. Never display the private bindings.
struct ProviderSetup: Equatable {
    enum Action: Equatable {
        case review(ProviderCandidate), choose, install, guide
        case connect, open, cancel, check, approvePlan, verifyAccount
        case recoverInstallation, recheckInstallation, refreshUsage
    }
    struct Option: Equatable {
        let title: String
        let action: Action
        init(_ title: String, _ action: Action) { self.title = title; self.action = action }
    }
    enum Phase { case checking, package, account, signingIn, ready, unavailable }

    let harness: ChatHarness
    let target: NativeTarget?
    private let version, request, reviewedAccount: String?
    private let reviewedPreview: NativeAccountPreview?
    private let hold: ProviderBlock?
    private let recoveryExpected: String?

    var recovery: UpdateRequest? {
        guard let target, let recoveryExpected, !recoveryExpected.isEmpty,
              hold == .installationChanged || hold == .workspaceChanged,
              primary?.action == .recoverInstallation else { return nil }
        let component = hold == .workspaceChanged ? "app" : harness.rawValue
        return UpdateRequest(target: target, action: .init(kind: "recover", component: component, expected: recoveryExpected))
    }

    func stillBound(to info: NativeProviderInfo, target: NativeTarget) -> Bool {
        self.target == target && info.id == harness.rawValue && reviewedAccount == info.account && info.version == version
    }
    private let discovery: ProviderConnections.Discovery
    private(set) var phase: Phase = .checking
    private(set) var title: String
    private(set) var detail = ""
    // Ready rows on first launch keep warnings without repeating the
    // account, plan or workspace shown in Models & accounts.
    private(set) var readyNotices = ""
    private(set) var connectionConsent: Consent?
    private(set) var diagnostics: [String] = []
    private(set) var skippedPackages: [String] = []
    private(set) var profileDetails: String?
    private(set) var detectedPackage: ProviderCandidate?
    var detectedVersion: String? { detectedPackage?.build }

    /// Batch consent is strictly for freshly previewed native sign-ins.
    /// Migrations and interactive logins always require an individual review.
    var canConnectTogether: Bool {
        reviewedAccount == nil && reviewedPreview?.account.isEmpty == false && primary?.action == .connect
    }
    private(set) var primary: Option?
    private(set) var alternatives: [Option] = []
    private(set) var cancel: Option?
    private(set) var working = false
    // The compact row is not consent. Show the installation, account or
    // billing terms in full before presenting the committing action.
    var requiresReview: Bool {
        switch primary?.action {
        case .review, .install, .connect, .approvePlan: true
        default: false
        }
    }

    var otherInstallations: [ProviderCandidate] {
        alternatives.compactMap { option in
            if case .review(let copy) = option.action { return copy }
            return nil
        }
    }
    var menuOptions: [Option] {
        alternatives.filter { option in
            if case .review = option.action { return false }
            return option.action != .check
        }
    }
    var rescan: Option? { alternatives.first { $0.action == .check } }
    var usesOptionsMenu: Bool { !menuOptions.isEmpty }

    func offers(_ action: Action) -> Bool {
        primary?.action == action || cancel?.action == action || alternatives.contains { $0.action == action }
    }

    static let hookNotice = "Managed Codex hooks can run local commands for all agents, see prompts and tool activity, and change or block actions."

    /// The first-run consent card omits account identity. Keep sign-in,
    /// verification and recovery instructions available in their own states.
    var hasConnectionPreview: Bool {
        connectionConsent != nil && reviewedPreview?.account.isEmpty == false
    }

    /// Keep pre-login and migration instructions intact. Full terms remain
    /// available alongside the concise first-run access and billing rows.
    struct Consent: Equatable {
        let introduction: String
        let access = "Agents use your CLI account, settings and integrations."
        let billing: String
        let workspace: String?

        init(_ harness: ChatHarness, introduction: String) {
            self.introduction = introduction.trimmingCharacters(in: .whitespacesAndNewlines)
            billing = harness == .cursor ? "Review Cursor plan access separately after sign-in." :
                "Your existing billing settings, fees and org policies apply."
            workspace = harness == .codex ?
                "Agents share this workspace and personal AGENTS.md. Trusted hooks can run commands and see prompts." : nil
        }
    }

    static func consent(_ harness: ChatHarness) -> String {
        let access = "Connecting lets agents use your CLI account, settings and native integrations. "
        let billing = harness == .cursor ? "Review plan access after sign-in." :
            "Your existing billing settings, charges and organization policies apply."
        let codex = harness == .codex ?
            " Agents share your active workspace and personal AGENTS.md. Trusted hooks can run commands and see prompts." : ""
        return access + billing + codex
    }

    init(target: NativeTarget?, provider: NativeProviderInfo?, discovery: ProviderConnections.Discovery,
         browser: ProviderConnections.Browser?, active: Bool, cancelling: Bool,
         notice: String?, hostError: String?, harness: ChatHarness = .codex, blocked: Bool = false,
         recovering: Bool = false) {
        self.harness = harness
        let name = harness.packageName
        title = "Checking " + name + "…"
        self.target = target
        self.discovery = discovery
        version = provider?.version
        request = provider?.connectID
        reviewedAccount = provider?.account
        reviewedPreview = provider?.preview
        hold = provider?.executionHold
        recoveryExpected = provider?.recoveryExpected
        guard target != nil, let provider else {
            if let hostError {
                phase = .unavailable
                title = "Workspace unavailable"
                detail = hostError
                primary = Option("Check again", .check)
            }
            return
        }
        if active {
            phase = .signingIn
            title = notice ?? "Connecting " + name + "…"
            working = browser == nil || browser == .waiting
            if cancelling { return }
            cancel = Option(request == nil ? "Cancel setup" : "Cancel sign-in", .cancel)
            if let browser {
                primary = Option(browser == .ready ? "Open auth.openai.com" : "Open again", .open)
                if browser == .waiting { detail = "Complete sign-in at auth.openai.com." }
            } else if request != nil {
                detail = "Follow any sign-in prompts from \(name). Cancelling won’t close your browser."
            }
            return
        }
        let account = ProviderAccount(provider)
        if recovering || hold == .recoveryRunning {
            working = true
            title = notice ?? "Checking saved work…"
            detail = "Messages stay paused until you review the queue."
            return
        }
        if let hold, hold.installationHold, !provider.needsPackage {
            phase = .unavailable
            let workspace = hold == .workspaceChanged || hold == .workspaceUnverified
            let subject = workspace ? "Multplx" : name
            title = hold == .restoreSession ? "Restore the original " + name + " and login" :
                subject + " installation needs review"
            detail = [notice, provider.reason].compactMap { $0 }.joined(separator: "\n")
            if (hold == .installationChanged || hold == .workspaceChanged), recoveryExpected?.isEmpty == false {
                primary = Option(workspace ? "Recover Multplx" : "Recover installation", .recoverInstallation)
            } else {
                primary = Option("Recheck installation", .recheckInstallation)
            }
            return
        }
        if account.status == .connected {
            if provider.executionBlocked {
                phase = .unavailable
                title = name + " signed in · Action required"
                detail = notice ?? provider.reason ?? "Review provider diagnostics in Updates & recovery."
                if hold == .usageLimit {
                    primary = Option("Refresh usage", .refreshUsage)
                } else {
                    primary = Option("Check again", .check)
                }
                return
            }
            phase = .ready
            title = name + ((provider.approvalWarning ?? provider.reason) == nil ? " ready" : " ready with limits")
            let notices = [notice, provider.approvalWarning, provider.reason].compactMap { $0 }
            readyNotices = notices.joined(separator: "\n")
            detail = ([account.display] + notices).joined(separator: "\n")
            return
        }
        guard provider.supportsSetup, provider.state != "unavailable" else {
            phase = .unavailable
            title = name + " unavailable"
            detail = provider.reason ?? "This host can’t verify the native CLI."
            return
        }
        if blocked {
            title = "Finish the current connection first."
            return
        }
        if account.status == .planReview {
            phase = .account
            title = "Cursor signed in · " + account.display
            detail = [notice, ProviderAccount.cursorTerms].compactMap { $0 }.joined(separator: "\n")
            primary = Option("Use my Cursor plan", .approvePlan)
            return
        }
        if account.status == .verificationRequired && !provider.needsMigration && !provider.needsPackage {
            phase = .account
            title = "Verify your " + name + " account"
            detail = notice ?? provider.reason ?? "Restore the original CLI account, then choose Verify."
            switch hold {
            case .authenticationExpired:
                title = "Renew your sign-in in " + name
                primary = Option("Verify renewed login", .verifyAccount)
            case .providerPolicy:
                title = "Review provider policy"
                primary = Option("Retry after policy review", .verifyAccount)
            case .accountChanged:
                title = "Restore your original " + name + " account"
                primary = Option("Verify original account", .verifyAccount)
            default:
                primary = Option("Verify", .verifyAccount)
            }
            return
        }
        if discovery == .checking || provider.state == "connecting" {
            working = true
            title = provider.needsPackage ? "Looking for \(name) on this Mac…" : "Checking \(name) sign-in…"
            return
        }
        if provider.needsPackage {
            configurePackage(provider, notice: notice)
            return
        }
        guard provider.canPreview else {
            phase = .unavailable
            title = name + " unavailable"
            detail = notice ?? account.detail ?? "Check the connection again."
            primary = Option("Check again", .check)
            return
        }
        phase = .account
        title = name + " installed"
        if let notice { diagnostics.append(notice) }
        if let reason = provider.reason, reason != notice { diagnostics.append(reason) }
        if provider.canChoosePackage {
            addOtherInstallations()
            alternatives.append(Option("Choose another CLI…", .choose))
        }
        if let preview = provider.preview, !preview.account.isEmpty {
            let display = ProviderAccount.maskedLabel(preview.accountDisplay, provider: provider.id) ?? "Authenticated"
            title = [display, UsageDetails.label(preview.organization)].compactMap { $0 }.joined(separator: " · ")
            if provider.needsMigration {
                let previous = "Previous private profile · " + account.display + "\n"
                guard preview.matchesLegacy == true else {
                    detail = previous + "The CLI account doesn’t match or couldn’t be confirmed. Restore the original account and check again. To use a different account for new work, disconnect in Models & accounts. Saved chats stay with their original account."
                    primary = Option("Check again", .check)
                    return
                }
                detail = previous + "The accounts match. Reconnect to keep compatible chats and leave previous credentials intact.\n\n"
            }
        } else if provider.state == "signed_out" {
            title = "Signed out of " + name
            detail = provider.needsMigration ?
                "Sign in with the same account as your previous private profile (\(account.display)). Multplx checks the match before reconnecting.\n\n" :
                "The official CLI will guide you through sign-in.\n\n"
        } else {
            if provider.needsMigration {
                detail = "Check your CLI account against the previous private profile (\(account.display)). Your chats and credentials are preserved."
            }
            primary = Option("Check account", .check)
            return
        }
        let verb = provider.needsMigration ? "Reconnect " : provider.preview == nil ? "Sign in to " : "Connect "
        primary = Option(verb + name, .connect)
        connectionConsent = Consent(harness, introduction: detail)
        detail += Self.consent(harness)
        profileDetails = "The CLI may refresh your login and save chats in its history. It can load native skills, plugins, MCP servers and hooks. Full Access can also enable project settings. Hooks can see prompts and tool activity, run local commands or change actions. Multplx shows only its own conversations. Connecting a different account preserves previous chats. They can only resume with their original account."
        alternatives.append(Option("Check again", .check))
    }

    private mutating func addOtherInstallations() {
        for copy in discovery.scan?.alternatives ?? [] {
            alternatives.append(Option(copy.label, .review(copy)))
        }
    }

    private mutating func configurePackage(_ provider: NativeProviderInfo, notice: String?) {
        phase = .package
        let scan = discovery.scan
        let name = harness.packageName
        if let issue = notice ?? provider.reason { diagnostics.append(issue) }
        if provider.needsMigration {
            diagnostics.append("Your previous profile and saved chats are preserved. Check a native CLI to compare accounts.")
        }
        if let candidate = scan?.candidate {
            detectedPackage = candidate
            title = name + " detected · " + candidate.label
            detail = candidate.requiresDownload == true ?
                "Verification downloads the official release from Cursor for comparison. This won’t sign in or authorize charges." :
                "Verify this executable and check your CLI account."
            primary = Option("Verify " + name, .review(candidate))
            skippedPackages = scan?.rejected?.map { $0.explanation(for: harness, skipped: true) } ?? []
            addOtherInstallations()
        } else {
            let outdated = scan?.rejected?.contains { $0.reason == "too_old" } == true
            title = discovery == .failed ? "Couldn’t check for " + name :
                name + (outdated ? " update required" : " CLI missing")
            diagnostics += scan?.rejected?.map { $0.explanation(for: harness) } ?? []
            if scan?.homebrew == true && !outdated {
                detail = "Install the official CLI for this Mac with Homebrew (brew install --cask \(harness.cask)). It will be available outside Multplx. Review the account before connecting."
                primary = Option("Install " + name, .install)
                alternatives.append(Option(harness == .cursor ? "View Cursor installer" : "Official instructions", .guide))
            } else {
                detail = "Install the official CLI (\(harness.minimumRelease) or later), then check again."
                primary = Option(harness == .cursor ? "View Cursor installer" : "Installation instructions", .guide)
            }
            if harness == .cursor {
                detail += " Cursor’s standalone installer may replace the agent and cursor-agent commands, including links to Grok Build. Review it before running."
            }
        }
        alternatives.append(Option("Choose CLI…", .choose))
        alternatives.append(Option("Check again", .check))
    }
}
