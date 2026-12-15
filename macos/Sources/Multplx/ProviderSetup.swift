import Foundation

extension NativeProviderInfo {
    var needsPackage: Bool { state == "missing" || (state == "failed" && version == nil) }
}

/// An action belongs to the workspace, package and login the user saw.
/// No provider credentials or authorization URLs enter the presentation.
struct ProviderSetup: Equatable {
    enum Action: Equatable {
        case use(ProviderPrompt.Consent)
        case open, cancel, check
    }
    struct Option: Equatable {
        let title: String
        let action: Action
        init(_ title: String, _ action: Action) { self.title = title; self.action = action }
    }
    enum Phase { case checking, package, account, signingIn, ready, unavailable }

    private let target: NativeTarget?
    private let version, request: String?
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

    private static let terms = "Use your ChatGPT account. Plan limits and charges apply."
    private static let installation = "Multplx verifies Codex and keeps a private copy for this workspace."
    private static let download = "Codex \(ProviderDownload.version) from OpenAI on GitHub (171 MB)."

    init(target: NativeTarget?, provider: NativeProviderInfo?, discovery: ProviderConnections.Discovery,
         browser: ProviderConnections.Browser?, active: Bool, interrupted: Bool, cancelling: Bool,
         notice: String?, hostError: String?) {
        self.target = target
        self.discovery = discovery
        version = provider?.version
        request = provider?.connectID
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
            switch discovery {
            case .detected(let copy):
                title = notice ?? "Codex \(copy.version) detected"
                primary = Option("Use detected Codex \(copy.version)", .use(.detected))
            case .missing: title = notice ?? "Choose Codex for this workspace"
            case .failed:
                title = notice ?? "Couldn’t check for a local copy"
                primary = Option("Retry detection", .check)
            case .checking: break
            }
            detail = Self.installation + " " + Self.terms
            #if arch(arm64)
            if primary == nil {
                primary = Option("Download and Connect", .use(.download))
                detail = Self.download + " " + detail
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
        } else {
            phase = .unavailable
            title = provider.state == "connecting" ? "Sign-in already in progress" : "Codex unavailable"
            detail = notice ?? provider.reason ?? "Check the workspace and try again."
            primary = Option("Check again", .check)
        }
    }
}
