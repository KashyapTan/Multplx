import SwiftUI
import Testing
@testable import Multplx

@MainActor
@Suite(.serialized)
struct ProviderWelcomeControlsTests {
    private func review(_ info: NativeProviderInfo, scan: ProviderScan = .init(candidate: nil),
                        notice: String? = nil) -> ProviderSetup {
        let target = NativeTarget(homeID: "home", ownerID: "owner", epoch: 1, conversationID: "main", taskID: "main",
                                  attemptID: "attempt", generation: 1, revision: 1, executionID: "exec", sessionID: nil,
                                  turnID: nil)
        return ProviderSetup(target: target, provider: info, discovery: .complete(scan), browser: nil, active: false,
                             cancelling: false, notice: notice, hostError: nil, harness: ChatHarness(rawValue: info.id)!)
    }

    @Test func onlySignInAndConnectionDisplayAccountConsent() throws {
        for provider in ChatHarness.allCases {
            let missing = NativeProviderInfo(id: provider.rawValue, state: "missing", supportsCLILogin: true)
            let install = review(missing, scan: ProviderScan(candidate: nil, homebrew: true))
            #expect(install.primary?.action == .install)
            #expect(install.connectionConsent == nil)
            #expect(install.detail.contains("outside Multplx"))
            if provider == .cursor { #expect(install.detail.contains("Grok Build")) }

            let signedOut = NativeProviderInfo(id: provider.rawValue, state: "signed_out", version: "fixture",
                                              supportsCLILogin: true)
            let login = review(signedOut)
            let consent = try #require(login.connectionConsent)
            #expect(consent.introduction.contains("official CLI"))
            #expect(consent.access.contains("CLI account"))
            #expect(consent.billing.contains(provider == .cursor ? "separately" : "existing billing settings"))
            #expect((consent.workspace != nil) == (provider == .codex))
            if provider == .codex {
                #expect(consent.workspace?.contains("AGENTS.md") == true)
                #expect(consent.workspace?.contains("run commands and see prompts") == true)
            }
            #expect(!login.canConnectTogether)
            #expect(!login.hasConnectionPreview)
            #expect(login.detail.hasSuffix(ProviderSetup.consent(provider)))

            var changed = signedOut
            changed.executionBlocked = true
            changed.executionBlockReason = "installation_changed"
            changed.recoveryExpected = "not-for-display"
            let recovery = review(changed)
            #expect(recovery.connectionConsent == nil)
            #expect(recovery.primary?.action == .recoverInstallation)
            #expect(recovery.recovery != nil)
        }
    }

    @Test func privateDiagnosticsNeverRemoveIndependentPlanWarnings() {
        let warning = ProviderAccount.cursorTerms
        let masked = "te…@ex… · Workspace Personal · Plan Plus"
        #expect(ProviderWelcomeControls.safe(masked) == masked)
        for message in ["https://auth.openai.com/start?state=private", "/Users/private/config", "Bearer private",
                        "private@example.com", "token=private"] {
            let result = ProviderWelcomeControls.safe(message + "\n" + warning)
            #expect(!result.contains("private"))
            #expect(result.hasSuffix(warning))
        }
    }

    @Test func readyWelcomeOmitsIdentityButKeepsOperationalRestrictions() async throws {
        let masked = "te…@ex…"
        let info = NativeProviderInfo(id: "codex", state: "connected", models: ["test"],
                                      reason: "Usage unavailable", account: "private-binding", version: "fixture",
                                      accountDisplay: masked + " · Personal · plus", authSource: "cli", supportsCLILogin: true)
        let setup = review(info, notice: "Review required")
        #expect(setup.phase == .ready)
        #expect(setup.detail.contains(masked))
        #expect(setup.readyNotices == "Review required\nUsage unavailable")
        let view = HostedView(ProviderWelcomeControls(connections: ProviderConnections(), setup: setup)
            .environment(\.accessibilityEnabled, true), width: 396, height: 240)
        defer { view.close() }
        try await view.wait(for: "ready account notices") {
            view.widgetElements().contains { $0.id == "provider-setup-detail" }
        }
        #expect(!view.widgetElements().contains { $0.label.contains(masked) || $0.value.contains(masked) })
        #expect(view.displayedText { $0.contains(masked) } == nil)
    }

    @Test func reviewedAccountsOmitTheIdentityRowButKeepConsentAndActions() async throws {
        for provider in ChatHarness.allCases {
            let masked = "te…@ex…"
            let label = switch provider {
            case .codex: masked + " · Personal · plus"
            case .claude: masked + " · Claude · max"
            case .cursor: masked
            }
            let preview = NativeAccountPreview(account: "private-binding", accountDisplay: label, organization: nil,
                                               matchesLegacy: nil, verifiedAtMs: 1)
            let info = NativeProviderInfo(id: provider.rawValue, state: "installed", version: "fixture",
                                          supportsCLILogin: true, preview: preview)
            let setup = review(info)
            // Settings and the underlying consent continue to identify this account.
            #expect(setup.title.contains(masked))
            #expect(setup.hasConnectionPreview)
            #expect(setup.profileDetails != nil)
            #expect(setup.offers(.connect))
            for scheme in [ColorScheme.light, .dark] {
                let view = HostedView(ProviderWelcomeControls(connections: ProviderConnections(), setup: setup)
                    .environment(\.colorScheme, scheme)
                    .environment(\.accessibilityEnabled, true), width: 396, height: 360)
                defer { view.close() }
                var expected: Set<String> = ["provider-setup-access", "provider-setup-detail", "provider-check-again",
                                             "provider-more-options", "chat-connect"]
                if provider == .codex { expected.insert("provider-setup-workspace") }
                try await view.wait(for: "\(provider.packageName) consent controls") {
                    expected.isSubset(of: Set(view.widgetElements().map(\.id)))
                }
                let rows = view.widgetElements()
                #expect(!rows.contains { $0.id == "provider-setup-status" || $0.id == "provider-profile-details" })
                #expect(!rows.contains { $0.label.contains(masked) || $0.value.contains(masked) })
                #expect(view.displayedText { $0.contains(masked) || $0.contains("private-binding") } == nil)
            }
        }
    }

    @Test func criticalTermsAppearBeforeTheActionAtNarrowWidths() async throws {
        for provider in ChatHarness.allCases {
            let setup = review(NativeProviderInfo(id: provider.rawValue, state: "signed_out",
                                                   version: "fixture", supportsCLILogin: true))
            let view = HostedView(ProviderWelcomeControls(connections: ProviderConnections(), setup: setup)
                .environment(\.accessibilityEnabled, true), width: 304, height: 650)
            defer { view.close() }
            var expected: Set<String> = ["provider-setup-status", "provider-setup-introduction", "provider-setup-access",
                                         "provider-setup-detail", "provider-profile-details", "provider-check-again",
                                         "provider-more-options", "chat-connect"]
            if provider == .codex { expected.insert("provider-setup-workspace") }
            try await view.wait(for: "complete \(provider.packageName) review") {
                expected.isSubset(of: Set(view.widgetElements().map(\.id)))
            }
            let rows = view.widgetElements()
            let action = try #require(rows.first { $0.id == "chat-connect" })
            let button = try #require(action.frame)
            #expect(!action.isEnabled) // no host attached to this preview
            for row in rows where ["provider-setup-access", "provider-setup-detail", "provider-setup-workspace"].contains(row.id) {
                let frame = try #require(row.frame)
                #expect(frame.minY >= button.maxY)
                #expect(frame.width <= view.host.bounds.width)
            }
        }
    }
}
