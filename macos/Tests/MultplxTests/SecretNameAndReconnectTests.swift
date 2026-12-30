import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct SecretNameAndReconnectTests {
    private let scope = WidgetSecretScope(homeID: "home", ownerID: "owner", sessionID: "session", account: "fixture")

    /// In-memory key descriptions only. Never post an event, access a
    /// pasteboard, or create or activate an application window.
    private func key(_ character: String, command: Bool = false, deleting: Bool = false) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: command ? [.command] : [],
                         timestamp: 1, windowNumber: 0, context: nil, characters: character,
                         charactersIgnoringModifiers: character, isARepeat: false, keyCode: deleting ? 51 : 0)
    }

    @Test func customNamePreviewAcceptsOnlyVerifiedSingleKeyboardEdits() {
        let draft = SecretNameDraft()
        for character in "build-test" {
            let accepted = draft.accept(draft.text + String(character), event: key(String(character)))
            #expect(accepted)
        }
        #expect(draft.text == "build-test" && draft.issue == nil)
        for event in [key("v", command: true), nil, key("z"), key("abc")] {
            let rejected = !draft.accept("other-task", event: event)
            #expect(rejected)
            let unchanged = draft.text == "build-test" && draft.issue != nil
            #expect(unchanged)
        }
        let removed = draft.accept("build-tst", event: key("", deleting: true))
        let restored = draft.accept("build-test", event: key("e"))
        #expect(removed && restored)
        let malformed = draft.accept("build-test\n", event: key("\n"))
        #expect(!malformed)
        draft.clear()
        #expect(draft.text.isEmpty && draft.issue == nil)
        let singlePaste = draft.accept("v", event: key("v", command: true))
        #expect(!singlePaste && draft.text.isEmpty)
    }

    @Test func strictCustomAliasesAndSeparateTemporaryNamesPreserveThePresets() async throws {
        let page = SecretsSettingsModel(scope: scope, vault: .session(), ready: { true },
                                        currentScope: { scope }, options: { [] })
        await page.load()
        #expect(page.names == ["work", "personal", "team", "project", "test"])
        for name in ["build-test", "plan", "qa-team", "abcdefghij-abcdefghij"] {
            #expect(page.nameAvailable(name, temporary: false))
        }
        for name in ["abc", "one-two-six", "one-", "x-team", "ABCteam", "my.name", "abcdefghijk",
                     "temp-work", "coo-kie", "token", "api-key", "allow", "work\\test"] {
            #expect(!page.nameAvailable(name, temporary: false))
        }
        page.open(.add)
        let input = WidgetSecretInput(bytes: Data(repeating: 76, count: 32))
        await page.apply(try #require(page.review), alias: "build-test", input: input)
        #expect(page.records?.first?.alias == "build-test")
        #expect(!page.nameAvailable("build-test", temporary: false))
        #expect(page.nameAvailable("build-test", temporary: true))
        page.open(.add)
        let overlap = WidgetSecretInput("build-team")
        await page.apply(try #require(page.review), alias: "build-team", input: overlap)
        #expect(page.issue != nil && page.records?.count == 1)
    }

    @Test func setupHintsRespectTheUTF8LengthWithoutShowingInput() {
        #expect(SecretVaultAccessSheet.guidance(for: 0).contains("20"))
        #expect(SecretVaultAccessSheet.guidance(for: 8).contains("12"))
        #expect(SecretVaultAccessSheet.guidance(for: 19).contains("One"))
        #expect(SecretVaultAccessSheet.guidance(for: 20) == SecretVaultAccessSheet.guidance(for: 256))
        #expect(SecretVaultAccessSheet.guidance(for: 257).contains("Shorten"))
    }

    private func source(_ generation: UInt64, version: UInt64 = 1, digest: String = "a",
                        fields: [String] = ["count"]) -> WidgetSecretSource {
        .init(widgetID: "metrics", version: version, generation: generation, digest: String(repeating: digest, count: 64),
              name: "private.metrics", fields: fields)
    }

    private func option(_ source: WidgetSecretSource) -> WidgetPrivateReadOption {
        WidgetPrivateReadOption(title: "Metrics", source: source)
    }

    @Test func aGenerationOnlyReconnectRequiresFreshReviewOfTheSameRecipient() async throws {
        var options = [option(source(3))]
        var ready = true
        let vault = WidgetSecretVault.session()
        let page = SecretsSettingsModel(scope: scope, vault: vault, ready: { ready },
                                        currentScope: { scope }, options: { options })
        let input = WidgetSecretInput(bytes: Data(repeating: 77, count: 32))
        let saved = try await vault.add(alias: "work", input: input, in: scope)
        let original = WidgetSecretBinding(source: source(3), destination: "https://api.example.com/metrics")
        let connected = try await vault.bind(saved, to: original, in: scope)
        await page.load()
        #expect(page.reconnectBinding(for: connected) == nil)
        for incompatible in [source(2), source(4, version: 2), source(4, digest: "b"), source(4, fields: ["active"])] {
            options = [option(incompatible)]
            page.open(.authorize(connected))
            #expect(page.review == nil && page.reconnectBinding(for: connected) == nil)
        }
        options = [option(source(4)), option(source(4))]
        #expect(page.reconnectBinding(for: connected) == nil)
        options = [option(source(4))]
        let renewal = WidgetSecretBinding(source: source(4), destination: original.destination)
        page.open(.authorize(connected))
        #expect(page.review?.binding == renewal)
        #expect(try await vault.list(in: scope) == [connected])
        ready = false
        await page.apply(try #require(page.review), confirming: renewal)
        #expect(try await vault.list(in: scope) == [connected])
        ready = true
        page.cancel(try #require(page.review))
        page.open(.authorize(connected))
        options = [option(source(5))]
        await page.apply(try #require(page.review), confirming: renewal)
        #expect(try await vault.list(in: scope) == [connected])

        let next = WidgetSecretBinding(source: source(5), destination: original.destination)
        page.cancel(try #require(page.review))
        page.open(.authorize(connected))
        #expect(page.review?.binding == next)
        let changed = WidgetSecretBinding(source: source(5), destination: "https://api.example.com/other")
        await page.apply(try #require(page.review), confirming: changed)
        #expect(try await vault.list(in: scope) == [connected])
        page.cancel(try #require(page.review))
        page.open(.authorize(connected))
        await page.apply(try #require(page.review), confirming: next)
        let reconnected = try #require(page.records?.first)
        #expect(reconnected.id == saved.id && reconnected.binding == next)
        #expect(reconnected.revision != connected.revision && reconnected.hasCurrentAccess)

        let other = WidgetSecretScope(homeID: "home", ownerID: "owner", sessionID: "session", account: "other")
        let inactive = try #require(try await vault.list(in: other).first)
        let otherPage = SecretsSettingsModel(scope: other, vault: vault, ready: { true },
                                             currentScope: { other }, options: { [option(source(6))] })
        await otherPage.load()
        #expect(otherPage.reconnectBinding(for: inactive) == nil)
    }
}
