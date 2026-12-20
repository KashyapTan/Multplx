import Foundation

enum ProviderSignIn: String, Sendable {
    case workspace = "private"
    case cli

    var label: String {
        switch self {
        case .workspace: "Private Multplx sign-in"
        case .cli: "Codex CLI profile"
        }
    }
}

extension NativeProviderInfo {
    var profileSwitchGuidance: String? {
        guard state == "connected", accountSource == .workspace, canUseCLI, cliProfile == true else { return nil }
        let action = id == "codex" ? "sign out of Multplx" : "disconnect from Multplx"
        return "To use your CLI profile, \(action) first. Existing chats still need this private sign-in."
    }

    var approvalWarning: String? {
        guard id == "codex", state == "connected", manualApprovalsUnavailable else { return nil }
        return "A Codex hook can approve actions automatically. Sessions requiring manual approvals are blocked, including sessions with MCP servers. Review PermissionRequest hooks with your administrator."
    }

    var canSwitchClaudeAccount: Bool {
        id == "claude" && state == "failed" && supportsPrivateLogin && canRetryPrivateLogin
            && version?.isEmpty == false && account == nil && connectID == nil
            && (authSource == nil || accountSource == .workspace)
    }

    var canUseCLI: Bool { (id == "codex" || id == "claude") && supportsCLILogin }
    var explicitSource: Bool { supportsCLILogin || supportsPrivateLogin }
    var canUsePrivate: Bool { id == "codex" || (["claude", "cursor"].contains(id) && supportsPrivateLogin) }
    var supportsSetup: Bool { canUseCLI || canUsePrivate }

    func allows(_ source: ProviderSignIn) -> Bool { source == .cli ? canUseCLI : canUsePrivate }

    func models(for role: String) -> [String] {
        guard roles?.contains(role) ?? (id == "codex" && !explicitSource) else { return [] }
        return ProviderAccount(self).models
    }

    /// Older private-only hosts had no source field. A host offering both
    /// modes must explicitly identify the account before it can be used.
    var accountSource: ProviderSignIn? {
        if let authSource { return ProviderSignIn(rawValue: authSource) }
        return !explicitSource && id == "codex" ? .workspace : nil
    }
}

enum ProviderStatus: Equatable {
    case checking, missing, installed, signedOut, connecting, connected, verificationRequired, planReview, unavailable, unknown
}

/// Derive account status exclusively from the current host. A successful
/// request receipt alone says nothing about the provider's identity.
struct ProviderAccount: Equatable, Sendable {
    let status: ProviderStatus
    var models: [String] = []
    var detail: String?
    var version: String?
    var display = "Account details unavailable"

    // The wire also carries a private binding. Never use it as a display
    // fallback, even partially. Accept only the adapter's masked projection.
    static func maskedLabel(_ value: String?, provider: String = "codex") -> String? {
        guard let value, value.utf8.count < 160 else { return nil }
        let parts = value.components(separatedBy: " · ")
        func masked(_ field: String, limit: Int) -> Bool {
            guard field.hasSuffix("…") else { return false }
            let prefix = field.dropLast().unicodeScalars
            return (1...limit).contains(prefix.count) && prefix.allSatisfy(CharacterSet.alphanumerics.contains)
        }
        let email = parts[0].components(separatedBy: "@")
        let maskedEmail = email.count == 2 && email.allSatisfy { masked($0, limit: 2) }
        if provider == "cursor" { return parts.count == 1 && maskedEmail ? value : nil }
        if provider == "claude" {
            guard parts.count == 2 || (parts.count == 3 && maskedEmail),
                  parts.suffix(2).first == "Claude", let plan = parts.last,
                  ["pro", "max", "ultra"].contains(plan) else { return nil }
            return (maskedEmail ? parts[0] + " · " : "") + "Claude " + plan.capitalized
        }
        let managed = parts.count == 4 && parts.last == "Managed hooks"
        guard provider == "codex", parts.count == 3 || managed else { return nil }
        guard parts[0] == "ChatGPT" || maskedEmail,
              ["Personal", "Workspace"].contains(parts[1]) || masked(parts[1], limit: 4) else { return nil }
        let plans = ["free", "go", "plus", "pro", "prolite", "promax", "team", "self serve business prolite",
                     "self serve business usage based", "business", "ent26", "hc consumption", "law", "finserv",
                     "enterprise cbp automation", "enterprise cbp usage based", "enterprise", "edu", "edu plus",
                     "edu pro", "sci", "sci plus"]
        let plan = plans.contains(parts[2]) ? parts[2].capitalized : "Unknown"
        let workspace = parts[1] == "Workspace" ? "Unavailable" : parts[1]
        return "\(parts[0]) · Workspace \(workspace) · Plan \(plan)" + (managed ? " · Managed hooks" : "")
    }

    init(_ info: NativeProviderInfo?) {
        guard let info else {
            status = .unknown
            return
        }
        version = info.version
        detail = info.reason
        switch info.state {
        case "missing": status = .missing
        case "installed": status = .installed
        case "signed_out": status = .signedOut
        case "connecting": status = .connecting
        case "verification_required":
            guard let source = info.accountSource, info.allows(source), info.account?.isEmpty == false,
                  info.id == "claude" || source == .cli || (info.id == "cursor" && source == .workspace) else {
                status = .unknown
                return
            }
            if let masked = Self.maskedLabel(info.accountDisplay, provider: info.id) { display = masked }
            status = .verificationRequired
        case "connected":
            guard let source = info.accountSource, info.allows(source) else {
                status = .unknown
                detail = "The sign-in method couldn’t be confirmed. Check the connection."
                return
            }
            var seen = Set<String>()
            let ids = info.models.filter { Self.validModel($0, limit: info.id == "cursor" ? 256 : 160) && seen.insert($0).inserted }
            guard let binding = info.account, !binding.isEmpty, info.version?.isEmpty == false,
                  !ids.isEmpty else {
                status = .unknown
                detail = "Check the account, installed version and available models again."
                return
            }
            if let masked = Self.maskedLabel(info.accountDisplay, provider: info.id) { display = masked }
            if info.id == "cursor" {
                guard info.requiresPlanConsent else {
                    status = .unknown
                    detail = "Cursor plan access couldn’t be verified."
                    return
                }
                guard info.planApproved else {
                    status = .planReview
                    detail = Self.cursorTerms
                    return
                }
            } else if info.requiresPlanConsent {
                status = .unknown
                detail = "Plan access couldn’t be verified."
                return
            }
            models = ids
            status = .connected
        case "unavailable", "changed": status = .unavailable
        default: status = .unknown
        }
    }

    static let cursorTerms = "Cursor may charge for use beyond your included limits. Multplx can’t check those limits."
    static let claudeTerms = "Use a personal Claude Pro, Max or Ultra plan. Keep extra usage off. Claude Code checks before each turn."

    static func validModel(_ id: String, limit: Int = 160) -> Bool {
        !id.isEmpty && id.utf8.count <= limit && !id.hasPrefix("-") && id.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || "-._:/+".contains($0))
        }
    }

    static func authorizationURL(_ raw: String, provider: ChatHarness) -> URL? {
        guard provider == .codex, raw.utf8.count <= 8192,
              let url = URL(string: raw), url.scheme == "https", url.host == "auth.openai.com",
              url.port == nil, url.user == nil, url.password == nil else { return nil }
        return url
    }
}
