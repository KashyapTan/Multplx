import SwiftUI
import Testing
@testable import Multplx

actor HomeUpdateFeed: GitHubTransport {
    var build: Int? = 168
    private(set) var calls = 0

    func publish(_ version: Int?) { build = version }

    func send(_ request: URLRequest) async throws -> GitHubResponse {
        calls += 1
        guard let build else { throw URLError(.notConnectedToInternet) }
        let formula = """
        class Multplx < Formula
          url "https://github.com/KashyapTan/Multplx/archive/\(String(repeating: "b", count: 40)).tar.gz"
          version "\(build)"
          sha256 "\(String(repeating: "a", count: 64))"
        end
        """
        return GitHubResponse(code: 200, payload: Data(formula.utf8))
    }
}

@MainActor
final class HomeUpdateFixture {
    let workspace: Workspace
    let feed = HomeUpdateFeed()
    let domain = "HomeUpdateTests.\(UUID())"
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private(set) var attempts: [UInt64] = []

    init(busy: Bool = false, automatic: Bool = true, channel: String = "homebrew") async throws {
        let defaults = try #require(UserDefaults(suiteName: domain))
        if !automatic { defaults.set(false, forKey: MacPreference.automaticUpdateChecks.rawValue) }
        let main = NativeAgent(target: AgentFixture.target("main", owner: "owner"), name: "Main",
                               role: "orchestrator", provider: "codex", state: busy ? "busy" : "idle",
                               hasPendingEffects: false)
        let snapshot = NativeHostSnapshot(ownerID: "owner", homeID: main.target.homeID, cursor: 7,
                                          service: "foreground", readOnly: false, observedAtMs: 1, agents: [main])
        let host = NativeHostStore(home: root, transport: ChatPeer(snapshot))
        let suffix = channel == "homebrew" ? ".brew" : ".dev"
        let tap = HomebrewUpdateCheck(channel: channel, identifier: MacAppRelease.product + suffix,
                                      app: root.appending(path: "Cellar/multplx/167/libexec/Multplx.app"),
                                      sourceVersion: "167")
        try #require(tap?.installed == 167)
        workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults,
                              updates: HomebrewUpdateStore(tap: tap, transport: feed))
        await host.refresh()
        try #require(host.isReady)
        try #require(workspace.setupHomeID == nil)
    }

    func cleanup() {
        workspace.widgetDefaults.removePersistentDomain(forName: domain)
        try? FileManager.default.removeItem(at: root)
    }

    var content: some View {
        VStack(spacing: 0) {
            OrbitHeader(workspace: workspace)
            Spacer()
            TextField("Message", text: .constant("Unsent draft")).padding()
        }
        .modifier(HomeUpdateLayer(workspace: workspace, covered: workspace.sheet != nil,
                                  install: { _, version, progress in
            self.attempts.append(version)
            progress("Preparing…")
            if self.attempts.count == 1 { throw WorkspaceFailure("Try again when online.") }
        }))
        .environment(workspace).environment(workspace.host).environment(workspace.store)
        .environmentObject(workspace.chat).defaultAppStorage(workspace.widgetDefaults)
        .environment(\.scenePhase, .active).environment(\.accessibilityEnabled, true)
    }
}

@MainActor @Suite(.serialized)
struct HomeUpdateTests {
    @Test func offersEachReleaseOnceWithoutTakingDraftFocusAndRetainsRetry() async throws {
        let fixture = try await HomeUpdateFixture(automatic: false)
        defer { fixture.cleanup() }
        let workspace = fixture.workspace
        let view = HostedView(fixture.content, width: 860, height: 360)
        defer { view.close() }
        try await view.wait(for: "draft") { view.views(NSTextField.self).contains(where: \.isEditable) }
        let editable = view.views(NSTextField.self).first { $0.isEditable }
        let field = try #require(editable)
        try #require(view.window.makeFirstResponder(field))
        let editor = try #require(view.window.firstResponder)
        #expect(await fixture.feed.calls == 0)
        #expect(view.inboxButton("workspace-update") == nil)

        await workspace.updates.refresh()
        try #require(workspace.updates.available == 168)
        try await view.wait(for: "toolbar update icon") { view.inboxButton("workspace-update") != nil }
        try await view.wait(for: "update anchor") { !workspace.updatePrompt.anchor.isEmpty }
        try await view.wait(for: "autopresentation") { workspace.updatePrompt.presented == 168 }
        try await view.wait(for: "automatic prompt") { view.inboxButton("home-update-action") != nil }
        #expect(view.window.firstResponder === editor)
        #expect(field.stringValue == "Unsent draft")
        #expect(AstraResources.icon("app-update") != nil)
        let toolbar = view.widgetElements().filter { $0.role == .button && $0.id.hasPrefix("workspace-") }
            .sorted { ($0.frame?.midX ?? 0) < ($1.frame?.midX ?? 0) }
        let firstActions = toolbar.prefix(4).map(\.id)
        #expect(firstActions == ["workspace-recenter", "workspace-update", "workspace-new-session", "workspace-new-thread"])
        let icon = try #require(toolbar.first { $0.id == "workspace-update" })
        #expect(icon.label == "Multplx update available")
        let prompt = workspace.updatePrompt
        #expect(prompt.presented == 168)
        try await view.pressInboxButton("home-update-later")
        try await view.wait(for: "defer") { prompt.presented == nil && view.inboxButton("workspace-update") != nil }
        let relaunched = HomeUpdatePrompt()
        relaunched.offer(168, defaults: workspace.widgetDefaults)
        #expect(relaunched.presented == nil)
        #expect(workspace.updates.available == 168)
        try await view.pressInboxButton("workspace-update")
        try await view.pressInboxButton("home-update-action")
        try await view.wait(for: "retry") {
            prompt.error(for: 168) == "Try again when online." && view.widgetElements().contains {
                $0.id == "home-update-action" && $0.label == "Retry" && $0.isEnabled
            }
        }
        try await view.pressInboxButton("home-update-action")
        try await view.wait(for: "relaunch pending") { fixture.attempts.count == 2 && prompt.installing }
        #expect(fixture.attempts == [168, 168])
        #expect(view.window.attachedSheet == nil)
    }

    @Test func checksAutomaticallyButDoesNotOfferAnUnknownOrUnverifiedVersion() async throws {
        let fixture = try await HomeUpdateFixture(busy: true)
        defer { fixture.cleanup() }
        let workspace = fixture.workspace
        let view = HostedView(fixture.content, width: 1024, height: 360)
        defer { view.close() }
        try await view.wait(for: "busy update") {
            view.widgetElements().contains { $0.id == "home-update-action" && !$0.isEnabled }
        }
        #expect(await fixture.feed.calls == 1)
        try await view.pressInboxButton("home-update-later")
        try await view.wait(for: "later") { workspace.updatePrompt.presented == nil }
        for version: Int? in [nil, 166, 167] {
            await fixture.feed.publish(version)
            await workspace.updates.refresh()
            try await view.wait(for: "no current offer") {
                workspace.updates.available == nil && view.inboxButton("workspace-update") == nil
            }
        }
        await fixture.feed.publish(169)
        await workspace.updates.refresh()
        try await view.wait(for: "newer build") {
            workspace.updatePrompt.presented == 169 && view.inboxButton("home-update-later") != nil
        }
        #expect(fixture.attempts.isEmpty)
    }

    @Test func failedRelaunchPreservesRecoveryAfterProgressIsHidden() async throws {
        let fixture = try await HomeUpdateFixture(automatic: false)
        defer { fixture.cleanup() }
        let workspace = fixture.workspace
        let prompt = workspace.updatePrompt
        prompt.presented = 168
        await prompt.install(168, host: workspace.host) { progress in
            progress("Closing workspace…")
            prompt.presented = nil
            workspace.host.finishSession()
            throw HomebrewUpdateIssue.reopen
        }
        #expect(workspace.host.draining)
        #expect(!prompt.installing)
        #expect(prompt.recovery == HomebrewUpdateIssue.reopen.localizedDescription)
        #expect(prompt.presented == nil)
        await prompt.install(168, host: workspace.host) { _ in Issue.record("Do not retry a stopped host") }
        await prompt.reopen {
            #expect(workspace.updateHandoff)
            throw HomebrewUpdateIssue.drafts
        }
        #expect(!workspace.updateHandoff)
        #expect(prompt.recovery == HomebrewUpdateIssue.drafts.localizedDescription)
        await prompt.reopen {
            await prompt.reopen { Issue.record("Duplicate reopen") }
        }
        #expect(workspace.updateHandoff)
    }

    @Test func developmentBuildsNeverInvokeThePackageManager() async throws {
        let fixture = try await HomeUpdateFixture(channel: "development")
        defer { fixture.cleanup() }
        let view = HostedView(fixture.content, width: 860, height: 360)
        defer { view.close() }
        try await view.wait(for: "developer notice") { view.inboxButton("home-update-later") != nil }
        #expect(!view.widgetElements().contains { $0.id == "home-update-action" })
        #expect(fixture.attempts.isEmpty)
    }
}
