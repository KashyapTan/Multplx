import SwiftUI
import Testing
@testable import Multplx

/// Replacing Settings really unmounts the editor, as it does during external
/// notification routing. Never present or activate an application window.
private struct InstructionsRouteFixture: View {
    let workspace: Workspace

    var body: some View {
        if workspace.sheet?.isSettings == true {
            RuntimeSetup(workspace: workspace, restoreStatusItem: { "" }, section: .instructions,
                         displayLimit: CGSize(width: 1080, height: 760), onClose: workspace.closeSettings)
        } else {
            Color.clear
        }
    }
}

@MainActor @Suite(.serialized)
struct PersonalInstructionsTests {
    @Test func sharedProfileIsReadOnDemandAndSaveVerifiesExactFile() async throws {
        let peer = SettingsPeer("connected")
        await peer.supportsCLI(true, source: "cli")
        await peer.setInstructions(.init(text: "Use tabs.\r\n", approved: true))
        let model = PersonalInstructions(host: await settingsHost(peer), demo: false)
        #expect(model.profile?.source == .cli)
        #expect(model.canOpen && !model.canSave)
        #expect(await peer.instructions.reads == 0)
        await model.open()
        #expect(model.locked && !model.canSave)
        #expect(model.draft == "Use tabs.\r\n")
        model.draft = "Never persist this."
        model.cancel()
        #expect(model.draft.isEmpty && !model.locked)
        #expect(await peer.instructions.writes == 0)

        await model.open()
        let text = "# Notes\r\n\tUse e\u{301} and 👩‍💻.\r\n"
        model.draft = text
        #expect(model.canSave)
        await model.save()
        let file = await peer.instructions
        #expect(file.reads == 3 && file.writes == 1)
        #expect(file.text?.utf8.elementsEqual(text.utf8) == true)
        #expect(model.saved && model.editing && !model.hasUnsavedChanges)
        #expect(model.draft.utf8.elementsEqual(text.utf8))
        #expect(!model.canSave)
        model.draft = "Unsaved follow-up"
        #expect(!model.saved && model.hasUnsavedChanges)
        await model.revert()
        #expect(model.draft.utf8.elementsEqual(text.utf8))
        #expect(!model.hasUnsavedChanges && !model.canSave)
        #expect(await peer.instructions.writes == 1)
    }

    @Test func disconnectedAccountHasNoPrivateEditorAndConnectedCLIHandlesEmptyFile() async {
        let peer = SettingsPeer("installed")
        await peer.supportsCLI(true)
        let host = await settingsHost(peer)
        let model = PersonalInstructions(host: host, demo: false)
        #expect(model.profile == nil && !model.canOpen)
        await peer.finish()
        await peer.supportsCLI(true, source: "cli")
        await peer.setInstructions(.init(approved: true))
        await host.refresh()
        await model.open()
        #expect(model.newFile && model.draft.isEmpty && !model.canSave)
        model.draft = String(repeating: "é", count: 32_769)
        #expect(!model.canSave)
        model.draft = "a\u{85}b"
        #expect(!model.canSave)
        model.draft = "a\0b"
        await model.save()
        #expect(await peer.instructions.writes == 0)
        model.draft = String(repeating: "é", count: 32_768)
        #expect(model.canSave)
        await model.save()
        #expect(model.saved)
        await model.open()
        #expect(!model.newFile && !model.canSave)
        model.draft = ""
        #expect(model.canSave)
        await model.save()
        #expect(await peer.instructions.text == "")
        #expect(await peer.instructions.writes == 2)
        #expect(await peer.connectSources.isEmpty)
    }

    @Test func migrationRequiresVerificationBeforeReadingPersonalFiles() async {
        let peer = SettingsPeer("verification_required")
        await peer.supportsCLI(true, source: "private")
        let model = PersonalInstructions(host: await settingsHost(peer), demo: false)
        #expect(model.profile == nil)
        await model.open()
        #expect(await peer.instructions.reads == 0)
    }

    @Test func existingProfilesNeedConsentAndDemoNeverReads() async {
        let peer = SettingsPeer("connected")
        await peer.supportsCLI(true, source: "cli")
        await peer.setInstructions(.init(text: "Use an outline."))
        let host = await settingsHost(peer)
        let model = PersonalInstructions(host: host, demo: false)
        #expect(model.unavailableReason?.contains("reconnect") == true)
        await model.open()
        await peer.supportsCLI(true, source: "private")
        await host.refresh()
        let demo = PersonalInstructions(host: host, demo: true)
        await demo.open()
        #expect(await peer.instructions.reads == 0)
        await model.open()
        #expect(!model.canSave)
        #expect(await peer.instructions.reads == 0)
    }

    @Test func unsafeUnavailableAndReadOnlyFilesStayClosed() async {
        let peer = SettingsPeer()
        let model = PersonalInstructions(host: await settingsHost(peer), demo: false)
        for code in ["unsafe", "unavailable", "unknown"] {
            await peer.setInstructions(.init(fault: code))
            await model.open()
            #expect(!model.editing && model.draft.isEmpty)
            #expect(model.issue?.contains("sensitive detail") == false)
            if code == "unsafe" { #expect(model.issue?.contains("AGENTS.override.md") == true) }
        }
        await peer.setInstructions(.init(text: "Do not display", editable: false))
        await model.open()
        #expect(model.issue?.contains("read-only") == true)
        #expect(model.draft.isEmpty && !model.editing)
        #expect(await peer.instructions.writes == 0)
    }

    @Test func transientFailurePreservesDraftAndDiskConflictsPreventRetry() async {
        let peer = SettingsPeer()
        let model = PersonalInstructions(host: await settingsHost(peer), demo: false)
        await model.open()
        model.draft = "Draft"
        await peer.setInstructions(.init(fault: "busy"))
        await model.save()
        #expect(model.draft == "Draft" && model.canSave)
        #expect(model.issue?.contains("Wait") == true)
        await peer.setInstructions(.init(text: "External change", revision: "external"))
        await model.save()
        #expect(model.issue?.contains("changed") == true)
        #expect(model.draft == "Draft" && !model.canSave)
        await model.save()
        #expect(await peer.instructions.writes == 1)
        await model.revert()
        #expect(model.draft == "External change")
        #expect(!model.hasUnsavedChanges && !model.canSave && !model.conflict)
        #expect(await peer.instructions.writes == 1)
    }

    @Test func unconfirmedWritesKeepEditsAndCannotBeRetriedBlindly() async {
        for fault in ["unconfirmed", nil] {
            let peer = SettingsPeer()
            let model = PersonalInstructions(host: await settingsHost(peer), demo: false)
            await model.open()
            model.draft = "Pending"
            await peer.setInstructions(.init(fault: fault, discardSave: true))
            await model.save()
            #expect(!model.saved && !model.canSave)
            #expect(model.draft == "Pending" && model.editing)
            #expect(model.issue?.contains("reopen") == true)
            await model.save()
            #expect(await peer.instructions.writes == 1)
        }
    }

    @Test func failedConflictReloadRetainsDraftAndStillBlocksWrites() async {
        let peer = SettingsPeer()
        let model = PersonalInstructions(host: await settingsHost(peer), demo: false)
        await model.open()
        model.draft = "My edits"
        await peer.setInstructions(.init(fault: "unconfirmed"))
        await model.save()
        #expect(model.conflict && !model.canSave)
        await model.revert()
        #expect(model.conflict && model.hasUnsavedChanges && model.draft == "My edits")
        await model.save()
        #expect(await peer.instructions.writes == 1)
        await peer.setInstructions(.init(text: "Read back from disk", revision: "updated"))
        await model.revert()
        #expect(!model.conflict && model.draft == "Read back from disk")
        #expect(await peer.instructions.writes == 0)
    }

    @Test func privacyNoticeAndCachedSnapshotNeverExposeTheDocument() async throws {
        #expect(ProviderSetup.consent(.codex).contains("AGENTS.md"))
        #expect(SetupSection.navigation.filter { $0 == .preferences }.count == 1)
        #expect(SetupSection.preferences.label == "Preferences")
        let peer = SettingsPeer("connected")
        await peer.supportsCLI(true, source: "cli")
        await peer.setInstructions(.init(text: "Private fixture content", approved: true))
        let host = await settingsHost(peer)
        let model = PersonalInstructions(host: host, demo: false)
        await model.open()
        let snapshot = try #require(host.snapshot)
        let cache = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        #expect(!cache.contains("Private fixture content"))
        #expect(!cache.contains("personal_instructions"))
    }

    @Test func externalInboxAndAgentRoutesKeepWorkspaceDraftUntilExplicitRevert() async throws {
        let peer = SettingsPeer("connected")
        await peer.supportsCLI(true, source: "cli")
        await peer.setInstructions(.init(text: "Original", approved: true))
        let host = await settingsHost(peer)
        let domain = "InstructionsRoute.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        let target = try #require(host.snapshot?.main?.target)
        workspace.sheet = .setup
        let page = HostedView(InstructionsRouteFixture(workspace: workspace)
            .defaultAppStorage(defaults).environment(\.accessibilityEnabled, true))
        defer { page.close() }
        func editor() -> NSTextView? {
            page.views(NSTextView.self).first { $0.accessibilityIdentifier() == "instructions-editor" }
        }
        try await page.wait(for: "opened original") { editor()?.string == "Original" }
        let initial = try #require(editor())
        initial.insertText(" draft", replacementRange: NSRange(location: 8, length: 0))
        #expect(workspace.personalInstructions.hasUnsavedChanges)
        // The status menu can assign a destination directly, bypassing the
        // normal close button and the Settings change-of-section handler.
        workspace.sheet = .activity
        try await page.wait(for: "Inbox replaced Settings and cleared the field") {
            editor() == nil && initial.string.isEmpty
        }
        #expect(workspace.personalInstructions.draft == "Original draft")
        workspace.sheet = .setup
        try await page.wait(for: "draft after status menu") { editor()?.string == "Original draft" }
        workspace.showInbox()
        try await page.wait(for: "Inbox action replaced Settings") { editor() == nil }
        workspace.sheet = .setup
        try await page.wait(for: "draft after Inbox") { editor()?.string == "Original draft" }
        try #require(workspace.showAgent(target))
        try await page.wait(for: "agent replaced Settings") { editor() == nil }
        workspace.sheet = .setup
        try await page.wait(for: "draft after agent") { editor()?.string == "Original draft" }
        #expect(await peer.instructions.reads == 1)
        #expect(await peer.instructions.writes == 0)
        await peer.setInstructions(.init(text: "External edit", approved: true, revision: "updated"))
        try await page.clickButton("Save")
        try await page.wait(for: "stale save refused") { workspace.personalInstructions.conflict }
        workspace.sheet = .activity
        try await page.wait(for: "Inbox after stale save") { editor() == nil }
        workspace.sheet = .setup
        try await page.wait(for: "conflicted draft restored") { editor()?.string == "Original draft" }
        #expect(workspace.personalInstructions.conflict && !workspace.personalInstructions.canSave)
        #expect(await peer.instructions.writes == 1)
        try await page.clickButton("Revert")
        try await page.wait(for: "external version loaded") { editor()?.string == "External edit" }
        try await page.clickButton("Done")
        try await page.wait(for: "clean document released") {
            workspace.sheet == nil && !workspace.personalInstructions.editing
        }
        #expect(workspace.personalInstructions.draft.isEmpty)
        #expect(await peer.instructions.writes == 1)
        #expect(await peer.instructions.text == "External edit")
    }

    @Test func unmountedDraftCannotBeSavedOrReopenedUnderADifferentProfile() async throws {
        let peer = SettingsPeer("connected")
        await peer.supportsCLI(true, source: "cli")
        await peer.setInstructions(.init(text: "Original", approved: true))
        let host = await settingsHost(peer)
        let model = PersonalInstructions(host: host, demo: false)
        let first = UUID(), second = UUID()
        model.attach(first)
        await model.open()
        let original = try #require(model.profile)
        model.draft = "Private draft"
        model.detach(first)
        await peer.changeAccount()
        await host.refresh()
        model.attach(second)
        let current = try #require(model.profile)
        #expect(current.source == original.source && current.account != original.account)
        #expect(model.profileChanged && !model.canOpen && !model.canSave && !model.saved)
        let page = HostedView(PersonalInstructionsSettings(model: model, showAccounts: {})
            .environment(\.accessibilityEnabled, true))
        defer { page.close() }
        // Static SwiftUI Text can be a virtual accessibility element without
        // a backing NSTextField. Verify the actual warning in either renderer.
        let warning = "Reconnect the original profile"
        try await page.wait(for: "original profile required") {
            page.widgetElements().contains { $0.value.contains(warning) || $0.label.contains(warning) }
                || page.displayedText(matching: { $0.contains(warning) }) != nil
        }
        #expect(page.views(NSTextView.self).allSatisfy {
            $0.accessibilityIdentifier() != "instructions-editor" && $0.string != "Private draft"
        })
        #expect(!page.widgetElements().contains {
            $0.label.contains("Private draft") || $0.value.contains("Private draft")
        })
        #expect(model.profileChanged && !model.canOpen && !model.canSave && !model.saved)
        await model.open()
        await model.save()
        await model.revert()
        model.detach(second)
        #expect(model.hasUnsavedChanges && model.draft == "Private draft")
        #expect(await peer.instructions.reads == 1)
        #expect(await peer.instructions.writes == 0)
    }

    @Test func onlyTheLastPresentationReleasesACleanProfile() async {
        let peer = SettingsPeer()
        await peer.setInstructions(.init(text: "Session text"))
        let model = PersonalInstructions(host: await settingsHost(peer), demo: false)
        let first = UUID(), second = UUID()
        model.attach(first)
        await model.open()
        model.attach(second)
        model.detach(first)
        #expect(model.editing && model.draft == "Session text")
        model.detach(second)
        #expect(!model.editing && model.draft.isEmpty)
        #expect(await peer.instructions.writes == 0)
    }

    @Test func reopeningThePaneKeepsExactDraftWithoutReloadingOrAutosaving() async throws {
        let peer = SettingsPeer()
        await peer.setInstructions(.init(text: "é"))
        let model = PersonalInstructions(host: await settingsHost(peer), demo: false)
        await model.open()
        model.draft = "e\u{301}"
        #expect(model.hasUnsavedChanges)
        let page = HostedView(PersonalInstructionsSettings(model: model, showAccounts: {})
            .environment(\.accessibilityEnabled, true), width: 620, height: 660)
        defer { page.close() }
        try await page.wait(for: "previous instructions draft") {
            page.views(NSTextView.self).contains { $0.string.utf8.elementsEqual(model.draft.utf8) }
        }
        #expect(await peer.instructions.reads == 1)
        try await page.clickButton("Revert")
        try await page.wait(for: "original bytes") { !model.hasUnsavedChanges }
        #expect(model.draft.utf8.elementsEqual("é".utf8))
        #expect(await peer.instructions.writes == 0)
    }

    @Test func emptyEditorAndScrollViewReportEditabilityAcrossPaneChanges() async throws {
        let peer = SettingsPeer("connected")
        await peer.supportsCLI(true, source: "cli")
        await peer.setInstructions(.init(approved: true))
        let model = PersonalInstructions(host: await settingsHost(peer), demo: false)
        func pane(active: Bool) -> some View {
            PersonalInstructionsSettings(model: model, showAccounts: {})
                .environment(\.accessibilityEnabled, true)
                .environment(\.settingsPageActive, active)
                .disabled(!active)
        }
        // Content area in a 1024 x 674 window.
        let page = HostedView(pane(active: true), width: 747, height: 596)
        defer { page.close() }
        func editor() -> NSTextView? {
            page.views(NSTextView.self).first { $0.accessibilityIdentifier() == "instructions-editor" }
        }
        try await page.wait(for: "empty personal instructions") { editor() != nil }
        let field = try #require(editor())
        let scroll = try #require(field.enclosingScrollView)
        #expect(field.string.isEmpty && model.newFile)
        #expect(field.isEditable && field.isAccessibilityEnabled() && scroll.isAccessibilityEnabled())
        field.insertText("KeepResponsesConcise", replacementRange: NSRange(location: 0, length: 0))
        #expect(model.draft == "KeepResponsesConcise" && model.canSave)
        for active in [false, true] {
            page.host.rootView = pane(active: active)
            try await page.wait(for: "instructions editability") { editor()?.isEditable == active }
            let current = try #require(editor())
            #expect(current.isAccessibilityEnabled() == active)
            #expect(current.enclosingScrollView?.isAccessibilityEnabled() == active)
            #expect(current.string == "KeepResponsesConcise")
        }
        try await page.clickButton("Revert")
        try await page.wait(for: "reverted empty instructions") { editor()?.string == "" }
        #expect(await peer.instructions.reads == 1)
        #expect(await peer.instructions.writes == 0)
    }

    @Test func editorIsPlainTextAccessibleAndHiddenOnAccountChange() async throws {
        let peer = SettingsPeer("connected")
        await peer.supportsCLI(true, source: "cli")
        await peer.setInstructions(.init(text: "Outline", approved: true))
        let host = await settingsHost(peer)
        let model = PersonalInstructions(host: host, demo: false)
        let page = HostedView(PersonalInstructionsSettings(model: model, showAccounts: {})
            .environment(\.accessibilityEnabled, true), width: 620, height: 660)
        defer { page.close() }
        func editor() -> NSTextView? {
            page.views(NSTextView.self).first { $0.accessibilityIdentifier() == "instructions-editor" }
        }
        try await page.wait(for: "instructions editor") { editor() != nil }
        let view = try #require(editor())
        #expect(await peer.instructions.reads == 1)
        #expect((view.enclosingScrollView?.frame.height ?? 0) > 400)
        #expect(view.font?.familyName == "Montserrat")
        #expect(view.font?.pointSize == 14)
        #expect(view.accessibilityLabel() == "Personal instructions, AGENTS.md")
        #expect(!view.isRichText && !view.importsGraphics && !view.isAutomaticQuoteSubstitutionEnabled)
        #expect(view.string == "Outline")
        view.insertText(" first.", replacementRange: NSRange(location: 7, length: 0))
        #expect(model.draft == "Outline first.")
        await peer.changeAccount()
        await host.refresh()
        #expect(model.profileChanged && !model.canSave)
        try await page.wait(for: "private editor removed") { editor() == nil && view.string.isEmpty }
        await model.save()
        #expect(await peer.instructions.writes == 0)
        model.cancel()
        #expect(model.draft.isEmpty && !model.locked)
    }
}
