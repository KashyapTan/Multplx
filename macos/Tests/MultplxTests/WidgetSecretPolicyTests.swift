import Foundation
import Testing
@testable import Multplx

struct WidgetSecretPolicyTests {
    private let credential = UUID()
    private let endpoint = SecretActionRecipient.https("https://stats.example.org/reading")
    private let scope = WidgetSecretScope(homeID: "lab", ownerID: "one", sessionID: "main", account: "fixture")

    private func actor(_ id: Int = 1, permission: String = "workspace_edit", name: String = "Research") -> SecretActionRequester {
        let suffix = String(id, radix: 16)
        return SecretActionRequester(principal: String(repeating: "0", count: 64 - suffix.count) + suffix,
                                     permission: permission, name: name)
    }

    private func empty() throws -> WidgetSecretPolicy {
        try WidgetSecretPolicy(alias: "weather", credentialID: credential, in: scope)
    }

    @Test func lookupNeedsOneExactActorAndCredentialInAnAuthenticatedScope() throws {
        let original = try empty()
        #expect(original.permission(for: actor(), in: scope) == nil)
        let policy = try original.remembering(actor(), recipient: endpoint, mode: .always, in: scope)
        let restored = try PropertyListDecoder().decode(WidgetSecretPolicy.self, from: PropertyListEncoder().encode(policy))
        let restart = WidgetSecretScope(homeID: "lab", ownerID: "two", sessionID: "main", account: "fixture")
        #expect(restored.permission(for: actor(), in: restart)?.mode == .always)
        #expect(restored.valid(alias: "weather", credentialID: credential, home: scope.home))
        #expect(!restored.valid(alias: "Weather", credentialID: credential, home: scope.home))
        #expect(!restored.valid(alias: "weather", credentialID: UUID(), home: scope.home))
        #expect(!restored.valid(alias: "weather", credentialID: credential, home: "other"))
        for different in [actor(2), actor(permission: "full_access"), actor(name: "Different")] {
            #expect(restored.permission(for: different, in: scope) == nil)
        }
        for other in [
            WidgetSecretScope(homeID: "lab", ownerID: "one", sessionID: "main"),
            WidgetSecretScope(homeID: "lab", ownerID: "", sessionID: "main", account: "fixture"),
            WidgetSecretScope(homeID: "lab", ownerID: "one", sessionID: "other", account: "fixture"),
            WidgetSecretScope(homeID: "other", ownerID: "one", sessionID: "main", account: "fixture")
        ] {
            #expect(restored.permissions(in: other).isEmpty)
        }
        let switched = WidgetSecretScope(homeID: "lab", ownerID: "one", sessionID: "main", account: "other")
        #expect(restored.permissions(in: switched).isEmpty)
        let independent = try restored.remembering(actor(), recipient: endpoint, mode: .ask, in: switched)
        #expect(independent.permission(for: actor(), in: scope)?.mode == .always)
        #expect(independent.permission(for: actor(), in: switched)?.mode == .ask)
    }

    @Test func everyEditInvalidatesPriorReviewsIncludingAskAllowAsk() throws {
        var policy = try empty().remembering(actor(), recipient: endpoint, mode: .ask, in: scope)
        let first = try #require(policy.permission(for: actor(), in: scope))
        policy = try policy.changing(first, to: .always, in: scope)
        let active = try #require(policy.permission(for: actor(), in: scope))
        policy = try policy.changing(active, to: .ask, in: scope)
        let revoked = try #require(policy.permission(for: actor(), in: scope))
        #expect(revoked != first && revoked.mode == .ask)
        #expect(throws: WidgetSecretError.stale) { try policy.changing(first, to: .always, in: scope) }
        #expect(throws: WidgetSecretError.stale) { try policy.removing(active, in: scope) }
        #expect(try policy.removing(revoked, in: scope) == nil)
    }

    @Test func replacingEitherActionRetainsOnlyTheReviewedRecipient() throws {
        // Decode inert descriptors. No executable, file lookup or code-signing
        // service is involved in the structural policy tests.
        func program(_ digest: String) throws -> SecretActionRecipient {
            let file = ["device": 1, "inode": 1, "size": 1024, "changed": 1, "nanos": 0]
            let item: [String: Any] = ["path": "/fixture/qa-check", "sha256": String(repeating: digest, count: 64),
                                        "codeHash": String(repeating: "f", count: 40), "file": file]
            let data = try JSONSerialization.data(withJSONObject: item)
            return .local(try JSONDecoder().decode(SecretLocalProgram.self, from: data))
        }
        let original = try program("a")
        let changed = try program("b")
        let full = actor(permission: "full_access")
        #expect(throws: WidgetSecretError.unauthorized) {
            try empty().remembering(actor(), recipient: original, mode: .always, in: scope)
        }
        var policy = try empty().remembering(full, recipient: original, mode: .always, in: scope)
        let saved = try #require(policy.permission(for: full, in: scope))
        #expect(saved.recipient == original && saved.recipient != changed)
        for next in [changed, endpoint, .https("https://stats.example.org/different")] {
            policy = try policy.remembering(full, recipient: next, mode: .ask, in: scope)
            let current = try #require(policy.permission(for: full, in: scope))
            #expect(current.recipient == next && current.mode == .ask)
            #expect(policy.permissions(in: scope).count == 1)
            #expect(throws: WidgetSecretError.stale) { try policy.changing(saved, to: .always, in: scope) }
        }
    }

    @Test func unsafeOrAmbiguousInputsCannotAcquireAuthority() throws {
        for name in ["", "a\u{202e}b", "a\u{200b}b", "a\nb", String(repeating: "z", count: 129)] {
            #expect(actor(name: name).name == "Agent")
        }
        #expect(actor(name: "  Reader  ").name == "Reader")
        let invalid = SecretActionRequester(principal: String(repeating: "F", count: 64), permission: "full_access", name: "Reader")
        #expect(!invalid.valid && invalid.fingerprint == "Unknown")
        #expect(!actor(permission: "read_only").valid)
        #expect(throws: WidgetSecretError.unauthorized) {
            try empty().remembering(invalid, recipient: endpoint, mode: .always, in: scope)
        }
        #expect(throws: WidgetSecretError.unauthorized) {
            try empty().remembering(actor(), recipient: .https("http://example.org/"), mode: .always, in: scope)
        }
        let policy = try empty().remembering(actor(), recipient: endpoint, mode: .always, in: scope)
        let data = try JSONEncoder().encode(policy)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let entries = try #require(object["entries"] as? [[String: Any]])
        object["entries"] = entries + entries
        let duplicate = try JSONDecoder().decode(WidgetSecretPolicy.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(!duplicate.valid(alias: "weather", credentialID: credential, home: scope.home))
        #expect(duplicate.permission(for: actor(), in: scope) == nil)
        #expect(String(reflecting: policy) == "<private>" && Mirror(reflecting: policy).children.isEmpty)
    }

    @Test func capacityRetainsExistingDecisionsAndAllowsEditsAndRemoval() throws {
        var policy = try empty()
        for index in 0..<16 {
            policy = try policy.remembering(actor(index), recipient: endpoint, mode: .always, in: scope)
        }
        #expect(throws: WidgetSecretError.permissionLimit) {
            try policy.remembering(actor(17), recipient: endpoint, mode: .always, in: scope)
        }
        let first = try #require(policy.permission(for: actor(), in: scope))
        policy = try policy.changing(first, to: .ask, in: scope)
        let revoked = try #require(policy.permission(for: actor(), in: scope))
        policy = try #require(try policy.removing(revoked, in: scope))
        policy = try policy.remembering(actor(17), recipient: endpoint, mode: .ask, in: scope)
        #expect(policy.permission(for: actor(), in: scope) == nil)
        #expect(policy.permission(for: actor(2), in: scope)?.mode == .always)
    }
}
