import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct SettingsHandoffTests {
    /// Exercise both the initial Inbox handoff and a later one delivered while
    /// Preferences is already active. The CLI stub never touches real accounts.
    @Test(arguments: [true, false])
    func approvedSignInDiscoversAccountsWithoutReplacingTheDraft(onMount: Bool) async throws {
        let suite = "SettingsHandoff.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let peer = SettingsPeer("connected")
        await peer.supportsCLI(true, source: "cli")
        await peer.setInstructions(.init(text: "Saved", approved: true))
        let host = await settingsHost(peer)
        let reader = CompanionGitHubReader(defaults: defaults, bundledClient: nil, cli: { _ in
            throw GitHubError.cliMissing
        })
        let workspace = Workspace(host: host, github: reader, welcomeDefaults: defaults)
        let model = workspace.personalInstructions
        let reviewed = try #require(model.profile)
        await model.open()
        try #require(model.editing)
        model.draft = "Unsaved changes"
        try #require(model.hasUnsavedChanges)
        if onMount {
            workspace.showInbox()
            workspace.showApprovedSettings(.githubSignIn)
        } else {
            workspace.sheet = .setup
        }
        let pane = RuntimeSetup(workspace: workspace, restoreStatusItem: { "" },
                                section: .preferences, displayLimit: CGSize(width: 1080, height: 760),
                                onClose: workspace.closeSettings)
            .defaultAppStorage(defaults).environment(\.accessibilityEnabled, true)
        let view = HostedView(pane)
        defer { view.close() }
        if !onMount {
            try await view.wait(for: "mounted Preferences") {
                view.widgetElements().contains { $0.id == "settings-menu-attention" }
            }
            workspace.showApprovedSettings(.githubSignIn)
        }
        try await view.wait(for: "GitHub discovery without a sign-in attempt") {
            workspace.settingsHandoff == nil && reader.scanIssue == .cliMissing && !reader.busy &&
                view.widgetElements().contains { $0.id == "github-refresh" }
        }
        #expect(reader.issue == nil)
        #expect(reader.connection == nil && reader.candidate == nil && reader.device == nil)
        #expect(workspace.settingsReturnsToInbox == onMount)
        #expect(workspace.takeSettingsHandoff() == nil)
        #expect(model.hasUnsavedChanges && model.draft == "Unsaved changes")
        workspace.showApprovedSettings(.personal(reviewed))
        try await view.wait(for: "return to the existing editor") {
            workspace.settingsHandoff == nil &&
                view.widgetElements().contains { $0.id == "instructions-revert" }
        }
        #expect(model.hasUnsavedChanges && model.draft == "Unsaved changes")
        #expect(await peer.instructions.reads == 1)
        #expect(await peer.instructions.writes == 0)
        #expect(workspace.takeSettingsHandoff() == nil)
    }
}
