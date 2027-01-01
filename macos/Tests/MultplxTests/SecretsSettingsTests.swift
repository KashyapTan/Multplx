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
        let cancelled = try #require(page.review)
        page.cancel(cancelled)
        await page.apply(cancelled, alias: "team", input: input())
        #expect(try await page.vault.list(in: scope).isEmpty)
        page.open(.add)
        #expect(page.names.contains("team"))
        await page.apply(try #require(page.review), alias: "team", input: input())
        let saved = try #require(page.records?.first)
        #expect(saved.binding == nil && saved.canBind && !saved.hasCurrentAccess)
        #expect(!page.names.contains("team") && page.names.contains("team-2"))
        let unsolicited = SecretsSettingsModel.PresentedReview(.authorize(saved))
        page.reviewConnection(binding(), in: unsolicited)
        await page.apply(unsolicited)
        #expect(try await page.vault.list(in: scope) == [saved])
        page.open(.authorize(saved))
        await page.apply(try #require(page.review))
        #expect(try await page.vault.list(in: scope) == [saved])
        page.reviewConnection(binding(), in: try #require(page.review))
        #expect(page.review?.binding == binding())
        #expect(try await page.vault.list(in: scope) == [saved])
        await page.apply(try #require(page.review), confirming: binding())
        let granted = try #require(page.records?.first)
        #expect(granted.binding == binding() && granted.hasCurrentAccess)
        #expect(page.availableOptions.isEmpty && page.review?.binding == nil)
        page.open(.replace(granted))
        await page.apply(try #require(page.review), input: input())
        let replaced = try #require(page.records?.first)
        #expect(replaced.id == saved.id && replaced.alias == saved.alias)
        #expect(replaced.binding == nil && !replaced.hasCurrentAccess)
        #expect(page.available(source))
        page.open(.delete(granted))
        #expect(page.review == nil)
        page.open(.delete(replaced))
        await page.apply(try #require(page.review))
        #expect(page.records == [] && page.review == nil && !page.saving)
    }

    @Test(arguments: [false, true])
    func queuedReplacementCannotConsumeAReopenedEditor(_ dismiss: Bool) async throws {
        let page = model()
        let original = try await page.vault.add(alias: "team", input: input(), in: scope, temporary: true)
        await page.load()
        page.open(.replace(original))
        let opened = try #require(page.review)
        let sheet = page.reviewBinding
        let pending = WidgetSecretInput(UUID().uuidString)
        // As in the Return handler, capture before enqueueing. Cancel and reopen
        // synchronously on the main actor before the queued work can enter.
        let late = Task { @MainActor in await page.apply(opened, input: pending) }
        if dismiss { sheet.wrappedValue = nil } else { page.cancel(opened) }
        page.open(.replace(original))
        let reopened = page.review
        sheet.wrappedValue = nil
        await late.value
        let fresh = try #require(reopened)
        let unchanged = try await page.vault.list(in: scope) == [original]
        try #require(unchanged)
        let preserved = page.review == fresh && fresh.id != opened.id && !page.saving && page.issue == nil
        try #require(preserved)
        await #expect(throws: WidgetSecretError.invalidInput) {
            try await page.vault.add(alias: "work", input: pending, in: scope, temporary: true)
        }
        await page.apply(fresh, input: WidgetSecretInput(UUID().uuidString))
        let saved = try #require(page.records?.first)
        let replaced = saved.id == original.id && saved.revision != original.revision && page.review == nil
        #expect(replaced)
    }

    @Test func backAndReviewingTheSameAddressRetiresThePriorConfirmation() async throws {
        let page = model()
        let item = try await page.vault.add(alias: "team", input: input(), in: scope)
        await page.load()
        page.open(.authorize(item))
        let address = binding()
        page.reviewConnection(address, in: try #require(page.review))
        let previous = try #require(page.review)
        page.back(previous)
        page.reviewConnection(address, in: try #require(page.review))
        let current = try #require(page.review)
        await page.apply(previous, confirming: address)
        let unchanged = try await page.vault.list(in: scope) == [item]
        let sameSheet = page.review == current && current.id == previous.id
        try #require(unchanged && sameSheet)
        await page.apply(current, confirming: address)
        let connected = page.records?.first?.binding == address && page.review == nil
        #expect(connected)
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
        await page.apply(try #require(page.review), alias: "work", input: input())
        let saved = try #require(page.records?.first)
        page.open(.authorize(saved))
        for address in ["http://api.example.com/", "https://api.example.com/path?sig=1",
                        "https://user@api.example.com/", "https://api.example.com/path#item"] {
            page.reviewConnection(binding(address), in: try #require(page.review))
            #expect(page.issue != nil && page.review?.binding == nil)
        }
        page.reviewConnection(binding(), in: try #require(page.review))
        page.back(try #require(page.review))
        #expect(page.review?.binding == nil)
        page.reviewConnection(binding("https://api.example.com/other"), in: try #require(page.review))
        await page.apply(try #require(page.review), confirming: binding())
        #expect(page.review?.binding == nil && page.records == [saved])
        page.reviewConnection(binding(), in: try #require(page.review))
        ready = false
        await page.apply(try #require(page.review), confirming: binding())
        #expect(page.review?.binding == nil)
        page.reviewConnection(binding(), in: try #require(page.review))
        #expect(page.review?.binding == nil)
        ready = true
        page.reviewConnection(binding(), in: try #require(page.review))
        options = [option, option]
        #expect(page.availableOptions.isEmpty)
        options = []
        await page.apply(try #require(page.review), confirming: binding())
        #expect(try await page.vault.list(in: scope) == [saved])
        options = [option]
        page.reviewConnection(binding(), in: try #require(page.review))
        let stale = try #require(page.review)
        current = WidgetSecretScope(homeID: "home", ownerID: "owner", sessionID: "other", account: "test")
        await page.apply(stale, confirming: binding())
        #expect(try await page.vault.list(in: scope) == [saved])
        #expect(page.review == nil && page.review?.binding == nil)
        current = scope
        page.close()
        #expect(page.records == nil && page.review == nil)
        await page.apply(stale, confirming: binding())
        #expect(try await page.vault.list(in: scope) == [saved])
    }

    @Test func revokeKeepsTheSecretAndExternalChangesCloseStaleReviews() async throws {
        let page = model()
        let saved = try await page.vault.add(alias: "team", input: input(), in: scope)
        let granted = try await page.vault.bind(saved, to: binding(), in: scope)
        await page.load()
        page.open(.revoke(granted))
        await page.apply(try #require(page.review))
        let revoked = try #require(page.records?.first)
        #expect(revoked.id == saved.id && revoked.binding == nil)
        page.open(.delete(revoked))
        let deletion = try #require(page.review)
        let replacement = try await page.vault.rotate(revoked, input: input(), in: scope)
        await page.load()
        #expect(page.review == nil)
        await page.apply(deletion)
        #expect(try await page.vault.list(in: scope) == [replacement])
    }

    @Test func onlyPickerNamesAndSafeErrorsReachThePage() async throws {
        let page = model()
        await page.load()
        page.open(.add)
        let rejected = input()
        await page.apply(try #require(page.review), alias: "not-a-choice", input: rejected)
        #expect(page.issue != nil && page.records == [])
        await page.apply(try #require(page.review), alias: "team", input: rejected)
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

    @Test func editingAnInvalidWidgetAddressClearsOnlyItsWarning() async throws {
        let page = model()
        let record = try await page.vault.add(alias: "work", input: input(), in: scope)
        await page.load()
        page.open(.authorize(record))
        let opened = try #require(page.review)
        let view = HostedView(SecretReviewSheet(model: page, opened: opened).environment(\.accessibilityEnabled, true),
                              width: 464, height: 390)
        defer { view.close() }
        view.window.simulatesKeyWindow = true
        try await view.selectAstraMenu("secret-request", option: "Sample · private.summary")
        try await view.wait(for: "private address field") { !view.views(SecretEntryField.self).isEmpty }
        let field = try #require(view.views(SecretEntryField.self).first)
        func warning() -> Bool {
            view.widgetElements().contains { ($0.label + $0.value).contains("Enter a direct HTTPS address") }
        }
        field.stringValue = "https://api.example.com/summary?view=full"
        field.submit?()
        try await view.wait(for: "invalid widget destination") { warning() }
        #expect(field.byteCount == 0)
        try field.editTestDestination(binding().destination)
        try await view.wait(for: "cleared widget warning") { !warning() }
        #expect(page.review?.binding == nil)
        field.submit?()
        try await view.wait(for: "explicit widget review") { page.review?.binding == binding() }
        #expect(try await page.vault.list(in: scope) == [record])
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
            let opened = try #require(page.review)
            if case .authorize = action { page.reviewConnection(binding(), in: opened) }
            let host = NSHostingView(rootView: SecretReviewSheet(model: page, opened: opened))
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
            page.cancel(opened)
        }
    }
}
