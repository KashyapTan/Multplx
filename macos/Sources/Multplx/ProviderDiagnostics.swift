import Foundation

struct ProviderDiagnostics: Decodable, Sendable {
    struct Failure: Decodable, Sendable {
        let operation, category, capability, recommendation: String
        let retryable: Bool
        let atMs: UInt64
        let stage: String?
        let elapsedMs, timeoutMs, correlationID: UInt64?
        enum CodingKeys: String, CodingKey {
            case operation, category, capability, recommendation, retryable, atMs = "at_ms"
            case stage, elapsedMs = "elapsed_ms", timeoutMs = "timeout_ms", correlationID = "correlation_id"
        }

        // Never export arbitrary wire strings. Only the host's stable diagnostic
        // codes and derived values are eligible for the portable report.
        var safeCategory: String {
            switch category {
            case "account_changed", "project_profile_overlap", "cursor_alias", "cursor_package", "cursor_runtime", "cursor_entitlement",
                 "signed_out", "invalid_auth", "credential_mode", "workspace_trust", "environment", "certificate", "proxy", "timeout", "outage",
                 "transport", "metadata", "organization_policy", "permission", "hooks", "tools", "installation",
                 "model", "quota", "billing", "recovery", "busy", "protocol", "oversize", "configuration": category
            default: "unknown"
            }
        }
        var safeOperation: String {
            ["verification", "usage", "execution", "discovery", "installation", "recovery"].contains(operation)
                ? operation : "unknown"
        }

        var safeStage: String {
            guard let stage, ["package", "profile", "prepare", "driver", "provider", "session_check",
                              "launch", "handshake", "discovery", "login", "cancel_login"].contains(stage)
            else { return "unknown" }
            return stage
        }

        private var safeNextStep: String {
            switch safeCategory {
            case "cursor_alias", "cursor_runtime", "cursor_package", "installation": "Recheck the CLI installation."
            case "cursor_entitlement", "model": "Review model access."
            case "account_changed": "Restore the original CLI account and workspace."
            case "project_profile_overlap": "Start a new session with a separate project folder."
            case "signed_out", "invalid_auth", "credential_mode": "Check the original CLI login."
            case "permission", "organization_policy", "hooks": "Review provider policy."
            case "billing", "quota": "Check spending limits and refresh usage."
            case "certificate", "proxy": "Review network settings and certificate trust."
            case "timeout", "transport", "recovery": "Check CLI activity and pending work before retrying."
            default: "Review provider diagnostics."
            }
        }

        var technicalDetails: [String] {
            var lines = ["Component: Provider CLI", "Stage: " + safeStage, "Code: " + safeCategory]
            if let elapsedMs { lines.append("Elapsed: \(elapsedMs) ms") }
            if let timeoutMs { lines.append("Timeout: \(timeoutMs) ms") }
            if let correlationID { lines.append("Host reference: \(correlationID)") }
            lines.append("Next step: " + safeNextStep)
            return lines
        }
    }

    let provider: String
    let checkedAtMs: UInt64
    let executable, origin: String?
    let customCertificate, proxy, recoveryReady: Bool
    let lastUsageAtMs: UInt64?
    let upgradeBlocked: Bool?
    let recovery: String
    let lastFailure: Failure?
    enum CodingKeys: String, CodingKey {
        case provider, executable, origin, proxy, recovery
        case lastUsageAtMs = "last_usage_at_ms", upgradeBlocked = "upgrade_blocked"
        case customCertificate = "custom_certificate", recoveryReady = "recovery_ready"
        case lastFailure = "last_failure", checkedAtMs = "checked_at_ms"
    }

    static func date(_ ms: UInt64?) -> String {
        guard let ms, (1...253_402_300_799_999).contains(ms) else { return "Not checked" }
        return Date(timeIntervalSince1970: Double(ms) / 1_000).formatted(date: .abbreviated, time: .standard)
    }

    func network(verified: UInt64?) -> String {
        if let failure = lastFailure, failure.atMs >= (verified ?? 0) {
            switch failure.safeCategory {
            case "certificate": return "Certificate verification failed"
            case "proxy": return "Proxy failed"
            case "timeout" where failure.timeoutMs == nil: return "Connection timed out"
            case "outage": return "Provider unavailable"
            case "transport": return "Connection interrupted"
            default: break
            }
        }
        // Verification can use locally cached credentials.
        return "No independent network test"
    }

    @MainActor static func read(host: NativeHostStore, target: NativeTarget,
                                provider: ChatHarness) async throws -> Self {
        struct Query: Encodable, Sendable {
            struct Action: Encodable, Sendable {
                let kind = "provider_diagnostics"
                let provider: String
            }
            let target: NativeTarget
            let action: Action
        }
        struct Reply: Decodable, Sendable { let value: ProviderDiagnostics }
        let query = Query(target: target, action: .init(provider: provider.rawValue))
        let reply: Reply = try await host.request("settings", query)
        guard host.snapshot?.main?.target == target, reply.value.provider == provider.rawValue else {
            throw NativeHostError.stale
        }
        return reply.value
    }
}

/// Retain only provider-native totals and available integration names, never
/// environment values, file paths or unrelated local Tool Library details.
struct ProviderInventory {
    let servers, skills, plugins, restricted: Int
    let integrations: [String]
    let partial: Bool
    let observedAt: UInt64?

    init?(_ catalog: LibraryCatalog, provider: ChatHarness) {
        let items = catalog.items.filter { $0.native?.provider == provider.rawValue }
        observedAt = catalog.nativeObservedAt?[provider.rawValue]
        guard observedAt != nil || !items.isEmpty else { return nil }
        servers = items.filter { $0.kind == "mcp" }.count
        skills = items.filter { $0.kind == "skill" && $0.native?.installed == true }.count
        plugins = items.filter { $0.kind == "plugin" }.count
        restricted = items.filter { $0.native?.restricted == true }.count
        integrations = items.filter {
            ["connector", "app", "application"].contains($0.kind) && $0.native?.available == true
        }.compactMap { UsageDetails.label($0.name) }
        partial = items.contains { $0.native?.partial == true }
    }
}

struct ProviderHealth {
    let provider: ChatHarness
    let info: NativeProviderInfo?
    let diagnostics: ProviderDiagnostics?
    let inventory: ProviderInventory?
    let now: Date

    var account: ProviderAccount { ProviderAccount(info) }
    var usage: UsageQuota { UsageQuota(info: info, previous: nil, checking: false, failure: nil, now: now) }

    var authentication: String {
        if info?.preview != nil { return "CLI sign-in verified" }
        switch account.status {
        case .connected, .planReview: return "Signed in"
        case .verificationRequired:
            return info?.executionHold == .accountChanged ? "Account or workspace changed" : "Verify original account"
        case .signedOut: return "Signed out"
        case .connecting: return "Checking sign-in"
        default:
            switch diagnostics?.lastFailure?.safeCategory {
            case "metadata" where provider == .cursor: return "Signed in · Account details unavailable"
            case "metadata": return "Account details unavailable"
            case "account_changed": return "Account or workspace changed"
            case "invalid_auth": return "Sign-in rejected"
            case "signed_out": return "Signed out"
            default: return "Unverified"
            }
        }
    }

    var readiness: String {
        if info?.executionHold?.installationHold == true {
            return info?.executionHold == .recoveryRunning ? "Checking saved work" : "Installation review required"
        }
        if info?.executionHold == .providerPolicy { return "Review provider policy" }
        switch account.status {
        case .connected:
            if diagnostics?.upgradeBlocked == true { return "Installation review required" }
            if usage.status == .observed(false) { return usage.title }
            if info?.executionBlocked == true { return "Execution blocked" }
            if info?.reason != nil || info?.manualApprovalsUnavailable == true { return "Ready with limitations" }
            return "Ready"
        case .planReview: return "Spending authorization required"
        case .missing: return "CLI required"
        case .connecting: return "Discovering capabilities"
        case .verificationRequired: return "Verify account"
        case .installed, .signedOut: return "Connect account"
        case .checking: return "Checking"
        case .unavailable, .unknown:
            switch diagnostics?.lastFailure?.safeCategory {
            case "organization_policy": return "Restricted by organization"
            case "certificate": return "Certificate verification failed"
            case "timeout", "transport": return "Connection failed"
            case "credential_mode": return "Check CLI credential mode"
            case "configuration", "environment": return "Configuration needs attention"
            case "outage": return "Provider unavailable"
            default: return "Unavailable"
            }
        }
    }

    var sanitizedReport: String {
        var lines = [
            "Multplx provider diagnostics", "Provider: " + provider.displayName,
            "Authentication: " + authentication, "Execution: " + readiness,
            "Profile: " + (info?.accountSource?.label ?? "Unselected"),
            "Models: \(info?.models.count ?? 0)", "Usage: " + usage.title,
            "Verified: " + ProviderDiagnostics.date(info?.verifiedAtMs)
        ]
        if let hold = info?.executionHold {
            lines.append("Execution hold: " + hold.rawValue)
            if hold.installationHold {
                lines.append("Recovery offered: \(info?.recoveryExpected?.isEmpty == false)")
            }
        }
        if let diagnostics {
            lines += ["Checked: " + ProviderDiagnostics.date(diagnostics.checkedAtMs),
                      "CLI selected: \(diagnostics.executable != nil)",
                      "Custom CA: \(diagnostics.customCertificate)", "Proxy: \(diagnostics.proxy)",
                      "Recovery preflight: " + (diagnostics.recoveryReady ? "passed" : "blocked")]
            if let failure = diagnostics.lastFailure {
                lines += ["Last failure: " + failure.safeOperation + " / " + failure.safeCategory,
                          "Failed: " + ProviderDiagnostics.date(failure.atMs), "Retryable: \(failure.retryable)"]
                lines += failure.technicalDetails
            }
        }
        if let inventory {
            lines += ["MCP servers: \(inventory.servers)", "Installed skills: \(inventory.skills)",
                      "Plugins: \(inventory.plugins)", "Available integrations: \(inventory.integrations.count)",
                      "Restricted items: \(inventory.restricted)", "Partial inventory: \(inventory.partial)"]
        }
        return lines.joined(separator: "\n")
    }
}
