import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct SecretsSettingsTests {
    private let scope = WidgetSecretScope(homeID: "home", ownerID: "owner", sessionID: "session", account: "test")
    private let source = WidgetSecretSource(widgetID: "metrics", version: 1, generation: 2,
                                            digest: String(repeating: "a", count: 64),
                                            name: "private.summary", fields: ["count", "active"])

    private func input() -> WidgetSecretInput { WidgetSecretInput(bytes: Data(repeating: 74, count: 32)) }

    private func binding(_ address: String = "https://api.example.com/summary") -> WidgetSecretBinding {
        WidgetSecretBinding(source: source, destination: address)
    }

    private func model() -> SecretsSettingsModel {
        SecretsSettingsModel(scope: scope, vault: .session(), ready: { true }, currentScope: { scope },
                             options: { [WidgetPrivateReadOption(title: "Sample", source: source)] })
    }

    @Test func savingReplacingAndDeletingRequireReviewAndNeverGrantAccess() async throws {
        let page = model()
        await page.load()
        #expect(page.records == [])
        page.open(.add)
        page.cancel()
        await page.apply(.add, alias: "team", input: input())
        #expect(try await page.vault.list(in: scope).isEmpty)
        page.open(.add)
        #expect(page.names.contains("team"))
        await page.apply(.add, alias: "team", input: input())
        let saved = try #require(page.records?.first)
        #expect(saved.binding == nil && saved.canBind && !saved.hasCurrentAccess)
        #expect(!page.names.contains("team") && page.names.contains("team-2"))
        page.reviewConnection(binding())
        await page.apply(.authorize(saved))
        #expect(try await page.vault.list(in: scope) == [saved])
        page.open(.authorize(saved))
        await page.apply(.authorize(saved))
        #expect(try await page.vault.list(in: scope) == [saved])
        page.reviewConnection(binding())
        #expect(page.reviewedConnection == binding())
        #expect(try await page.vault.list(in: scope) == [saved])
        await page.apply(.authorize(saved), confirming: binding())
        let granted = try #require(page.records?.first)
        #expect(granted.binding == binding() && granted.hasCurrentAccess)
        #expect(page.availableOptions.isEmpty && page.reviewedConnection == nil)
        page.open(.replace(granted))
        await page.apply(.replace(granted), input: input())
        let replaced = try #require(page.records?.first)
        #expect(replaced.id == saved.id && replaced.alias == saved.alias)
        #expect(replaced.binding == nil && !replaced.hasCurrentAccess)
        #expect(page.available(source))
        page.open(.delete(granted))
        #expect(page.review == nil)
        page.open(.delete(replaced))
        await page.apply(.delete(replaced))
        #expect(page.records == [] && page.review == nil && !page.saving)
    }

    @Test func staleScopesChangedSourcesAndSignedLinksCannotReuseApproval() async throws {
        var current: WidgetSecretScope? = scope
        let option = WidgetPrivateReadOption(title: "Sample", source: source)
        var options = [option]
        var ready = true
        let page = SecretsSettingsModel(scope: scope, vault: .session(), ready: { ready },
                                        currentScope: { current }, options: { options })
        await page.load()
        page.open(.add)
        await page.apply(.add, alias: "work", input: input())
        let saved = try #require(page.records?.first)
        page.open(.authorize(saved))
        for address in ["http://api.example.com/", "https://api.example.com/path?sig=1",
                        "https://user@api.example.com/", "https://api.example.com/path#item"] {
            page.reviewConnection(binding(address))
            #expect(page.issue != nil && page.reviewedConnection == nil)
        }
        page.reviewConnection(binding())
        page.back()
        #expect(page.reviewedConnection == nil)
        page.reviewConnection(binding("https://api.example.com/other"))
        await page.apply(.authorize(saved), confirming: binding())
        #expect(page.reviewedConnection == nil && page.records == [saved])
        page.reviewConnection(binding())
        ready = false
        await page.apply(.authorize(saved), confirming: binding())
        #expect(page.reviewedConnection == nil)
        page.reviewConnection(binding())
        #expect(page.reviewedConnection == nil)
        ready = true
        page.reviewConnection(binding())
        options = [option, option]
        #expect(page.availableOptions.isEmpty)
        options = []
        await page.apply(.authorize(saved), confirming: binding())
        #expect(try await page.vault.list(in: scope) == [saved])
        options = [option]
        page.reviewConnection(binding())
        current = WidgetSecretScope(homeID: "home", ownerID: "owner", sessionID: "other", account: "test")
        await page.apply(.authorize(saved), confirming: binding())
        #expect(try await page.vault.list(in: scope) == [saved])
        #expect(page.review == nil && page.reviewedConnection == nil)
        current = scope
        page.close()
        #expect(page.records == nil && page.review == nil)
        await page.apply(.authorize(saved), confirming: binding())
        #expect(try await page.vault.list(in: scope) == [saved])
    }

    @Test func revokeKeepsTheSecretAndExternalChangesCloseStaleReviews() async throws {
        let page = model()
        let saved = try await page.vault.add(alias: "team", input: input(), in: scope)
        let granted = try await page.vault.bind(saved, to: binding(), in: scope)
        await page.load()
        page.open(.revoke(granted))
        await page.apply(.revoke(granted))
        let revoked = try #require(page.records?.first)
        #expect(revoked.id == saved.id && revoked.binding == nil)
        page.open(.delete(revoked))
        let replacement = try await page.vault.rotate(revoked, input: input(), in: scope)
        await page.load()
        #expect(page.review == nil)
        await page.apply(.delete(revoked))
        #expect(try await page.vault.list(in: scope) == [replacement])
    }

    @Test func onlyPickerNamesAndSafeErrorsReachThePage() async throws {
        let page = model()
        await page.load()
        page.open(.add)
        let rejected = input()
        await page.apply(.add, alias: "not-a-choice", input: rejected)
        #expect(page.issue != nil && page.records == [])
        await page.apply(.add, alias: "team", input: rejected)
        #expect(page.issue == WidgetSecretError.invalidInput.errorDescription)
        #expect(try await page.vault.list(in: scope).isEmpty)
        let error = NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "untrusted"])
        #expect(SecretsSettingsModel.message(for: error) == "Couldn’t update secrets. Try again.")
    }

    @Test func scopeRequiresALiveIdentityAndOneConnectedAccountForGrants() throws {
        var snapshot = AgentFixture.snapshot()
        #expect(AgentFixture.snapshot(readOnly: true).widgetSecretScope == nil)
        let base = try #require(snapshot.widgetSecretScope)
        #expect(base.principal == nil)
        let provider = NativeProviderInfo(id: "codex", state: "connected", account: "fixture")
        snapshot.providers = [provider]
        #expect(snapshot.widgetSecretScope?.principal == nil)
        snapshot.workspaceSessionID = "session"
        let current = try #require(snapshot.widgetSecretScope)
        #expect(current.principal != nil && current.home == base.home)
        snapshot.providers[0].executionBlocked = true
        #expect(snapshot.widgetSecretScope?.principal == nil)
        snapshot.providers[0].executionBlocked = false
        snapshot.providers[0].requiresPlanConsent = true
        #expect(snapshot.widgetSecretScope?.principal == nil)
        snapshot.providers[0].planApproved = true
        #expect(snapshot.widgetSecretScope == current)
        snapshot.providers = [provider, provider]
        #expect(snapshot.widgetSecretScope?.principal == nil)
        snapshot.providers = [NativeProviderInfo(id: "codex", state: "disconnected", account: "fixture")]
        #expect(snapshot.widgetSecretScope?.principal == nil)
    }

    @Test func onlyPublicWidgetNamesCanAppearAsConnectionLabels() {
        #expect(WidgetPrivateReadOption(title: "Daily metrics", source: source).settingsTitle == "Daily metrics")
        for name in ["https://example.com", "Unknown\nAction", "Secret token", "a@b.test"] {
            #expect(WidgetPrivateReadOption(title: name, source: source).settingsTitle == source.widgetID)
        }
    }

    @Test func nativeFieldProtectsEntryAndClearsOnEveryExit() throws {
        let field = SecretEntryField(frame: .zero)
        let entry = SecretEntryHandle()
        entry.field = field
        let cell = try #require(field.cell as? NSSecureTextFieldCell)
        #expect(cell.echosBullets && !cell.allowsUndo && !field.isAutomaticTextCompletionEnabled)
        #expect(SecretEntryField.restorableStateKeyPaths.isEmpty)
        let editor = NSTextView(frame: .zero)
        try #require(field.textShouldBeginEditing(editor))
        #expect(!editor.allowsUndo && !editor.isAutomaticTextCompletionEnabled && editor.inlinePredictionType == .no)
        #expect(!editor.isAutomaticTextReplacementEnabled && !editor.isAutomaticSpellingCorrectionEnabled)
        if #available(macOS 15, *) { #expect(editor.writingToolsBehavior == .none) }
        field.stringValue = String(repeating: "J", count: 32)
        let protected = field.isAccessibilityProtectedContent() && field.accessibilityValue() == nil &&
            field.accessibilitySelectedText() == nil && field.accessibilityString(for: NSRange(location: 0, length: 1)) == nil
        #expect(protected)
        let input = try #require(entry.takeInput())
        input.discard()
        let cleared = field.stringValue.isEmpty
        #expect(cleared)
        field.stringValue = String(repeating: "K", count: 32)
        let rejected = entry.takeDestination() == nil && field.stringValue.isEmpty
        #expect(rejected)
        field.stringValue = binding().destination
        #expect(entry.takeDestination() == binding().destination)
        field.stringValue = String(repeating: "M", count: 32)
        SecretEntry.dismantleNSView(field, coordinator: ())
        let dismissed = field.stringValue.isEmpty && field.submit == nil
        #expect(dismissed)
    }

    @Test func addAndReplaceMountBlankNativeInputsAndReviewsMountNone() async throws {
        let page = model()
        let record = try await page.vault.add(alias: "work", input: input(), in: scope)
        await page.load()
        func fields(in view: NSView) -> [SecretEntryField] {
            if let field = view as? SecretEntryField { return [field] }
            return view.subviews.flatMap(fields)
        }
        for action in [SecretReview.add, .replace(record), .authorize(record), .delete(record)] {
            page.open(action)
            if case .authorize = action { page.reviewConnection(binding()) }
            let host = NSHostingView(rootView: SecretReviewSheet(model: page, request: action))
            host.frame = NSRect(x: 0, y: 0, width: 464, height: 360)
            host.layoutSubtreeIfNeeded()
            #expect(host.window == nil)
            let inputs = fields(in: host)
            if action == .add || action == .replace(record) {
                let blank = inputs.count == 1 && inputs.first?.stringValue.isEmpty == true
                #expect(blank)
            } else {
                #expect(inputs.isEmpty)
            }
            page.cancel()
        }
    }
}
