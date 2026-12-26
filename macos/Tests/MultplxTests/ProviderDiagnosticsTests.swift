import Foundation
import Testing
@testable import Multplx

struct ProviderDiagnosticsTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func provider(_ id: ChatHarness, details: String) throws -> NativeProviderInfo {
        let data = Data("""
        {"id":"\(id.rawValue)","state":"connected","account":"secret-binding","account_display":"secret-mail",
         "auth_source":"cli","supports_cli_login":true,"version":"1.0","models":["secret-model"],
         "requires_plan_consent":\(id == .cursor),"plan_approved":\(id == .cursor),"verified_at_ms":1799999998000,
         "usage":{"observed_at_ms":1800000000000,"allowed":null,"details":\(details)}}
        """.utf8)
        return try JSONDecoder().decode(NativeProviderInfo.self, from: data)
    }

    @Test func organizationSpendingWithoutWindows() throws {
        let info = try provider(.codex, details: """
        {"currency":"usd","remaining_percent":68,"organization":"secret-team","spend_limit_reached":false,
         "subscription":"future plan","billing_model":"credits","scope":"individual","consumed":"32","remaining":"68",
         "spending_limit":"100","credit_balance":"0","extra_usage_enabled":true,"new_provider_field":true}
        """)
        let health = ProviderHealth(provider: .codex, info: info, diagnostics: nil, inventory: nil, now: now)
        #expect(health.authentication == "Signed in")
        #expect(health.readiness == "Ready")
        #expect(health.usage.status == .observed(nil))
        #expect(health.usage.windows.isEmpty)
        #expect(health.usage.details?.balance == "68% remaining")
        let rows = try #require(health.usage.details?.rows)
        #expect(rows.contains { $0.label == "Consumed" && $0.value == "32 USD" })
        #expect(rows.contains { $0.label == "Extra usage" && $0.value == "Enabled" })
        #expect(info.denialExpiry(now: now) == nil)
        let cache = String(decoding: try JSONEncoder().encode(info), as: UTF8.self)
        #expect(!cache.contains("secret-team"))
        #expect(!cache.contains("verified_at_ms"))
    }

    @Test func absentTelemetryNeverBlocksAndExplicitRestrictionsExpire() throws {
        for id in ChatHarness.allCases {
            let empty = try provider(id, details: #"{"subscription":"unknown","remaining_percent":105}"#)
            let unknown = ProviderHealth(provider: id, info: empty, diagnostics: nil, inventory: nil, now: now)
            #expect(unknown.usage.status == .unavailable)
            #expect(unknown.readiness == "Ready")
            #expect(empty.denialExpiry(now: now) == nil)
            let extra = try provider(id, details: #"{"extra_usage_enabled":true,"remaining_percent":0}"#)
            #expect(extra.denialExpiry(now: now) == nil)
            for (field, label) in [("rate_limit_reached", "Rate limit reached"),
                                   ("spend_limit_reached", "Spending limit reached")] {
                let denied = try provider(id, details: "{\"\(field)\":true}")
                let restricted = ProviderHealth(provider: id, info: denied, diagnostics: nil, inventory: nil, now: now)
                #expect(restricted.readiness == label)
                #expect(restricted.authentication == "Signed in")
                #expect(denied.denialExpiry(now: now) == now.addingTimeInterval(60))
                #expect(denied.denialExpiry(now: now.addingTimeInterval(60)) == nil)
            }
        }
    }

    @Test func consentAndInstallationHoldsPreserveSignIn() throws {
        var info = try provider(.cursor, details: #"{"organization":"T…","subscription":"Enterprise"}"#)
        info.planApproved = false
        var health = ProviderHealth(provider: .cursor, info: info, diagnostics: nil, inventory: nil, now: now)
        #expect(health.authentication == "Signed in")
        #expect(health.readiness == "Spending authorization required")
        #expect(health.usage.status == .unavailable)
        info.planApproved = true
        info.executionBlocked = true
        health = ProviderHealth(provider: .cursor, info: info, diagnostics: nil, inventory: nil, now: now)
        #expect(health.authentication == "Signed in")
        #expect(health.readiness == "Execution blocked")
    }

    @Test func cursorMetadataFailureIsDistinctFromSignInRejection() throws {
        let info = NativeProviderInfo(id: "cursor", state: "failed")
        for (category, label) in [("metadata", "Signed in · Account details unavailable"),
                                  ("invalid_auth", "Sign-in rejected"), ("signed_out", "Signed out")] {
            let wire = Data("""
            {"provider":"cursor","checked_at_ms":1800000000000,"custom_certificate":false,
             "proxy":false,"recovery_ready":false,"recovery":"Not connected",
             "last_failure":{"operation":"verification","category":"\(category)","capability":"Account",
                             "retryable":false,"recommendation":"Verify","at_ms":1799999999000}}
            """.utf8)
            let report = try JSONDecoder().decode(ProviderDiagnostics.self, from: wire)
            let health = ProviderHealth(provider: .cursor, info: info, diagnostics: report, inventory: nil, now: now)
            #expect(health.authentication == label)
            #expect(health.readiness == "Unavailable")
        }
    }

    @Test func localProjectOverlapKeepsTheAccountReadyAndDiagnosticsPathFree() throws {
        let info = try provider(.codex, details: "{}")
        let wire = Data("""
        {"provider":"codex","checked_at_ms":1800000000000,"custom_certificate":false,
         "proxy":false,"recovery_ready":false,"recovery":"Connected",
         "last_failure":{"operation":"execution","category":"project_profile_overlap","capability":"CLI",
                         "retryable":false,"recommendation":"secret-path","at_ms":1799999999000}}
        """.utf8)
        let report = try JSONDecoder().decode(ProviderDiagnostics.self, from: wire)
        let failure = try #require(report.lastFailure)
        let health = ProviderHealth(provider: .codex, info: info, diagnostics: report, inventory: nil, now: now)
        #expect(health.readiness == "Ready")
        #expect(health.sanitizedReport.contains("execution / project_profile_overlap"))
        #expect(!health.sanitizedReport.contains("secret-path"))
        #expect(failure.technicalDetails.contains("Next step: Start a new session with a separate project folder."))
    }

    @Test func exportExcludesAllDynamicProviderContent() throws {
        let info = try provider(.claude, details: #"{"subscription":"secret-plan","organization":"secret-org"}"#)
        let wire = Data("""
        {"provider":"claude","checked_at_ms":1800000000000,"executable":"/secret-path","origin":"secret-origin",
         "custom_certificate":true,"proxy":true,"recovery_ready":false,"recovery":"secret-conversation",
         "last_failure":{"operation":"secret-operation","category":"certificate","capability":"secret-field",
                         "retryable":false,"recommendation":"secret-detail","at_ms":1799999999000}}
        """.utf8)
        let report = try JSONDecoder().decode(ProviderDiagnostics.self, from: wire)
        #expect(report.network(verified: info.verifiedAtMs) == "Certificate verification failed")
        let health = ProviderHealth(provider: .claude, info: info, diagnostics: report, inventory: nil, now: now)
        #expect(health.sanitizedReport.contains("unknown / certificate"))
        #expect(!health.sanitizedReport.contains("secret"))
        #expect(!health.sanitizedReport.contains("/secret-path"))
    }

    @Test func proxyDraftRejectsCredentialsBeforeReview() {
        for value in ["http://user:password@proxy.invalid:80", "https://proxy.invalid:80?token=value",
                      "http://proxy.invalid:80#fragment", "host%40proxy", "one\ntwo"] {
            #expect(!ProviderLaunchChange.acceptsInput(value))
        }
        #expect(ProviderLaunchChange.acceptsInput("https://proxy.invalid:8080"))
        #expect(ProviderLaunchChange.acceptsInput("localhost,.example.invalid,127.0.0.1"))
    }

    @Test func launchChangesStayScopedAndRequireSeparateReset() throws {
        let url = URL(fileURLWithPath: "/fixture/nonstandard-profile")
        var profileWrites = [(URL?, String)]()
        var proxyWrites = [(String, String)]()
        let folder = ProviderLaunchChange(kind: .folder(url))
        #expect(!folder.explanation(provider: .cursor).contains(url.path))
        #expect(folder.explanation(provider: .cursor).contains("Verify the original account"))
        #expect(profileWrites.isEmpty)
        for change in [folder, ProviderLaunchChange(kind: .folder(nil)),
                       ProviderLaunchChange(kind: .proxy(reset: false)), ProviderLaunchChange(kind: .proxy(reset: true))] {
            try change.apply(provider: .cursor, endpoint: "https://proxy.invalid:8888", bypass: "localhost",
                             saveProfile: { profileWrites.append(($0, $1)) }, saveProxy: { proxyWrites.append(($0, $1)) })
        }
        #expect(profileWrites.map { $0.1 } == ["cursor", "cursor"])
        #expect(profileWrites.map { $0.0 } == [url, nil])
        #expect(proxyWrites.map { $0.0 } == ["https://proxy.invalid:8888", ""])
        #expect(proxyWrites.map { $0.1 } == ["localhost", ""])
    }

    @Test func individualLimitAndCreditsRemainSeparate() throws {
        let info = try provider(.codex, details: #"{"currency":"USD","spending_limit":"Unlimited","unlimited":false}"#)
        let rows = try #require(info.usage?.details?.rows)
        #expect(rows.contains { $0.label == "Spending limit" && $0.value == "Unlimited" })
        #expect(rows.contains { $0.label == "Unlimited credits" && $0.value == "No" })
    }
}
