import Foundation
import os
import Testing
@testable import Multplx

struct WidgetSecretVaultTests {
    let scope = WidgetSecretScope(homeID: "lab", ownerID: "a", sessionID: "main", account: "provider|example")
    let source = WidgetSecretSource(widgetID: "board", version: 1, generation: 2, digest: String(repeating: "1", count: 64),
                                    name: "private.stats", fields: ["pending", "ready"])
    let endpoint = "https://stats.example.org/v1/totals"

    private func input() -> WidgetSecretInput { WidgetSecretInput(UUID().uuidString) }

    @Test func inputAndRecordsCannotBeUsedAsPreviews() async throws {
        let vault = WidgetSecretVault.session()
        let input = input()
        let record = try await vault.add(alias: WidgetSecretVault.suggestedAlias(), input: input, in: scope)
        for object: Any in [input, record, vault, scope] {
            #expect(String(reflecting: object) == "<private>")
            #expect(Mirror(reflecting: object).children.isEmpty)
        }
        #expect(record.canBind && !record.hasCurrentAccess)
        #expect(record.binding == nil)
        await #expect(throws: WidgetSecretError.invalidInput) {
            try await vault.add(alias: "another", input: input, in: scope)
        }
        let slice = Data(repeating: 65, count: 24).dropFirst(3)
        let discarded = WidgetSecretInput(bytes: slice)
        discarded.discard()
        discarded.discard()
        await #expect(throws: WidgetSecretError.invalidInput) {
            try await vault.rotate(record, input: discarded, in: scope)
        }
        let rotated = try await vault.rotate(record, input: WidgetSecretInput(bytes: slice), in: scope)
        #expect(rotated.canBind)
    }

    @Test func namesAreBoundedAndCaseInsensitive() async throws {
        let vault = WidgetSecretVault.session()
        for alias in ["", "_leading", "1abc", "a.b", "space here", "one\nline", "sk-example",
                      "ghp_preview", "π", String(repeating: "a", count: 41)] {
            #expect(!WidgetSecretVault.validAlias(alias))
        }
        let consumed = input()
        await #expect(throws: WidgetSecretError.invalidAlias) {
            try await vault.add(alias: "bad/name", input: consumed, in: scope)
        }
        await #expect(throws: WidgetSecretError.invalidInput) {
            try await vault.add(alias: "board", input: consumed, in: scope)
        }
        let accidental = UUID().uuidString
        await #expect(throws: WidgetSecretError.invalidAlias) {
            try await vault.add(alias: "a" + accidental, input: WidgetSecretInput(accidental), in: scope)
        }
        let second = try await vault.add(alias: "Team_daily-1", input: input(), in: scope)
        let first = try await vault.add(alias: "alternate", input: input(), in: scope)
        await #expect(throws: WidgetSecretError.duplicate) {
            try await vault.add(alias: "team_DAILY-1", input: input(), in: scope)
        }
        let items = try await vault.list(in: scope)
        #expect(items == [first, second])
        let other = WidgetSecretScope(homeID: "other", ownerID: "a", sessionID: "main", account: "provider|example")
        #expect(try await vault.list(in: other).isEmpty)
        await #expect(throws: WidgetSecretError.stale) { try await vault.delete(first, in: other) }
        #expect(try await WidgetSecretVault.session().list(in: scope).isEmpty)
    }

    @Test func onlyBoundedTextCanBeStoredAndOnlyBearerTokensCanBind() async throws {
        let vault = WidgetSecretVault.session()
        let binding = WidgetSecretBinding(source: source, destination: endpoint)
        for bytes in [Data(), Data([255]), Data([0, 65]), Data(" \n ".utf8), Data(repeating: 65, count: 4097)] {
            await #expect(throws: WidgetSecretError.invalidInput) {
                try await vault.add(alias: "one", input: WidgetSecretInput(bytes: bytes), in: scope)
            }
        }
        for raw in ["multiple\nlines", "short", String(repeating: "=", count: 40),
                    "part=middle\(UUID().uuidString)", UUID().uuidString + "\r\n"] {
            let item = try await vault.add(alias: "one", input: WidgetSecretInput(raw), in: scope)
            #expect(!item.canBind)
            await #expect(throws: WidgetSecretError.invalidBinding) { try await vault.bind(item, to: binding, in: scope) }
            try await vault.delete(item, in: scope)
        }
        let full = try await vault.add(alias: "one", input: WidgetSecretInput(bytes: Data(repeating: 65, count: 4096)), in: scope)
        #expect(full.canBind)
        let padded = try await vault.rotate(full, input: WidgetSecretInput(UUID().uuidString + "+/._~=="), in: scope)
        #expect(padded.canBind)
    }

    @Test func bindingRotationRevocationAndDeletionInvalidatePriorSelections() async throws {
        let vault = WidgetSecretVault.session()
        let first = try await vault.add(alias: "one", input: input(), in: scope)
        let binding = WidgetSecretBinding(source: source, destination: endpoint)
        let bound = try await vault.bind(first, to: binding, in: scope)
        #expect(bound.id == first.id && bound.revision != first.revision && bound.binding == binding && bound.hasCurrentAccess)
        let another = try await vault.add(alias: "another", input: input(), in: scope)
        await #expect(throws: WidgetSecretError.duplicate) { try await vault.bind(another, to: binding, in: scope) }
        await #expect(throws: WidgetSecretError.stale) { try await vault.rotate(first, input: input(), in: scope) }
        let revoked = try await vault.revoke(bound, in: scope)
        #expect(revoked.binding == nil && !revoked.hasCurrentAccess && revoked.revision != bound.revision)
        let rebound = try await vault.bind(revoked, to: binding, in: scope)
        let rotated = try await vault.rotate(rebound, input: input(), in: scope)
        #expect(rotated.binding == nil && rotated.revision != rebound.revision && rotated.id == bound.id)
        await #expect(throws: WidgetSecretError.stale) { try await vault.delete(rebound, in: scope) }
        try await vault.delete(rotated, in: scope)
        let recreated = try await vault.add(alias: "one", input: input(), in: scope)
        #expect(recreated.id != first.id && recreated.binding == nil)
        await #expect(throws: WidgetSecretError.stale) { try await vault.bind(rotated, to: binding, in: scope) }
    }

    @Test func scopedBindingsPermitFreshControlsAndNeverCarryToAnotherIdentity() async throws {
        let vault = WidgetSecretVault.session()
        let added = try await vault.add(alias: "one", input: input(), in: scope)
        let binding = WidgetSecretBinding(source: source, destination: endpoint)
        let item = try await vault.bind(added, to: binding, in: scope)
        for changed in [
            WidgetSecretScope(homeID: "lab", ownerID: "a", sessionID: "other", account: "provider|example"),
            WidgetSecretScope(homeID: "lab", ownerID: "a", sessionID: "main", account: "provider|another"),
            WidgetSecretScope(homeID: "lab", ownerID: "a")
        ] {
            let list = try await vault.list(in: changed)
            #expect(list.first?.hasCurrentAccess == false)
            await #expect(throws: WidgetSecretError.stale) { try await vault.revoke(item, in: changed) }
            if changed.principal == nil, let reviewed = list.first {
                await #expect(throws: WidgetSecretError.invalidBinding) { try await vault.bind(reviewed, to: binding, in: changed) }
            }
        }
        let relaunched = WidgetSecretScope(homeID: "lab", ownerID: "b", sessionID: "main", account: "provider|example")
        let refreshed = try await vault.list(in: relaunched)
        #expect(refreshed.first?.id == item.id && refreshed.first?.hasCurrentAccess == true)
        await #expect(throws: WidgetSecretError.stale) { try await vault.delete(item, in: relaunched) }
        await #expect(throws: WidgetSecretError.stale) {
            try await vault.list(in: WidgetSecretScope(homeID: "", ownerID: "b"))
        }
    }

    @Test func userSelectedDestinationCannotEmbedTheValue() async throws {
        let vault = WidgetSecretVault.session()
        let raw = String(UUID().uuidString.lowercased().prefix(20))
        let record = try await vault.add(alias: "one", input: WidgetSecretInput(raw), in: scope)
        let binding = WidgetSecretBinding(source: source, destination: endpoint + "/" + raw)
        await #expect(throws: WidgetSecretError.invalidBinding) { try await vault.bind(record, to: binding, in: scope) }
        #expect(try await vault.list(in: scope).first?.binding == nil)
    }

    @Test func destinationIsExactCanonicalHTTPS() {
        #expect(WidgetSecretBinding.validDestination(endpoint))
        #expect(WidgetSecretBinding.validDestination("https://stats.example.org/"))
        for bad in ["http://example.org/", "https://a@foo.example.org/", "https://example.org:443/",
                    "https://example.org", "https://Example.org/", "https://localhost/", "https://foo.local/",
                    "https://127.0.0.1/", "https://foo.0x7f/", "https://[::1]/", "https://foo.internal/", "https://foo.xn--abc1/",
                    "https://foo.bar./", "https://foo.bar/%2F", "https://foo.bar//", "https://foo.bar/./",
                    "https://foo.bar/../x", "https://foo.bar/redirect", "https://foo.bar/session",
                    "https://foo.bar/path?query=1", "https://foo.bar/#fragment", "https://foo.bar/\n",
                    "https://foo.bar/\(String(repeating: "x", count: 256))"] {
            #expect(!WidgetSecretBinding.validDestination(bad))
        }
    }

    @Test func requireAnExactPrivateReleaseAndBoundedProjection() {
        func valid(_ id: String = "board", _ version: UInt64 = 1, _ generation: UInt64 = 1,
                   _ digest: String? = nil, name: String = "private.stats", fields: [String] = ["value"]) -> Bool {
            WidgetSecretSource(widgetID: id, version: version, generation: generation, digest: digest ?? source.digest,
                               name: name, fields: fields).valid
        }
        #expect(valid())
        #expect(!valid("Board") && !valid("board", 0) && !valid("board", 1, 0))
        #expect(!valid("board", 1, 1, "1"))
        #expect(!valid("board", 1, 1, String(repeating: "A", count: 64)))
        #expect(!valid(name: "public.stats") && !valid(name: "private.bad/path"))
        for fields in [[], ["x", "x"], [".path"], ["1thing"], (0..<9).map { "field\($0)" }] {
            #expect(!valid(fields: fields))
        }
    }

    @Test func concurrentSubmissionsConsumeAnInputOnce() async throws {
        let vault = WidgetSecretVault.session()
        let shared = input()
        let accepted = await withTaskGroup(of: Bool.self) { group in
            for alias in ["alpha", "beta"] {
                group.addTask { [scope] in (try? await vault.add(alias: alias, input: shared, in: scope)) != nil }
            }
            var count = 0
            for await success in group where success { count += 1 }
            return count
        }
        #expect(accepted == 1)
        #expect(try await vault.list(in: scope).count == 1)
    }

    @Test func notificationsContainOnlyChangedSourceDeclarationsForThisVault() async throws {
        let vault = WidgetSecretVault.session()
        let changes = OSAllocatedUnfairLock(initialState: [[WidgetSecretSource]]())
        let observer = NotificationCenter.default.addObserver(forName: .widgetSecretVaultDidChange,
                                                              object: vault, queue: nil) { note in
            guard let sender = note.object as? WidgetSecretVault, sender === vault, note.userInfo?.count == 1,
                  let sources = note.userInfo?["sources"] as? [WidgetSecretSource] else { return }
            changes.withLock { $0.append(sources) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let item = try await vault.add(alias: "one", input: input(), in: scope)
        let binding = WidgetSecretBinding(source: source, destination: endpoint)
        let bound = try await vault.bind(item, to: binding, in: scope)
        try await WidgetSecretVault.session().add(alias: "other", input: input(), in: scope)
        try await vault.revoke(bound, in: scope)
        let events = changes.withLock { $0 }
        #expect(events == [[], [source], [source]])
    }
}
