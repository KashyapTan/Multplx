import SwiftUI
import Testing
@testable import Multplx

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
        #expect(model.saved && !model.editing && model.draft.isEmpty)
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
        model.cancel()
        await model.open()
        #expect(model.draft == "External change")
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

    @Test func privacyNoticeAndCachedSnapshotNeverExposeTheDocument() async throws {
        #expect(ProviderSetup.consent(.codex).contains("AGENTS.md"))
        #expect(SetupSection.navigation.filter { $0 == .preferences }.count == 1)
        #expect(SetupSection.preferences.label == "User Preferences")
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

    @Test func editorIsPlainTextAccessibleAndHiddenOnAccountChange() async throws {
        let peer = SettingsPeer("connected")
        await peer.supportsCLI(true, source: "cli")
        await peer.setInstructions(.init(text: "Outline", approved: true))
        let host = await settingsHost(peer)
        let model = PersonalInstructions(host: host, demo: false)
        let page = HostedView(UserPreferencesSettings(model: model, showAccounts: {}), width: 620, height: 660)
        defer { page.close() }
        func editor() -> NSTextView? {
            page.views(NSTextView.self).first { $0.accessibilityIdentifier() == "instructions-editor" }
        }
        #expect(editor() == nil)
        await model.open()
        try await page.wait(for: "instructions editor") { editor() != nil }
        let view = try #require(editor())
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
