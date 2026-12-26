import SwiftUI
import Testing
@testable import Multplx

private struct SkillsFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var home: URL { root.appendingPathComponent("Workspace with spaces") }
    var file: URL { root.appendingPathComponent("Local tools/SKILL.md") }
    var global: URL { root.appendingPathComponent(".agents/skills/accessibility/SKILL.md") }
    private(set) var list = "", disabled = "", added = ""

    init(namesakes: Bool = false) throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "Existing skill".write(to: file, atomically: true, encoding: .utf8)
        func item(_ name: String, _ source: String, _ description: String, enabled: Bool = true,
                  reason: String = "") -> [String: Any] {
            ["id": "id-\(name)", "name": name, "source": source, "description": description,
             "enabled": enabled, "available": reason.isEmpty, "reason": reason, "explicitOnly": source == "custom",
             "path": source == "global" ? global.path : home.appendingPathComponent("\(name)/SKILL.md").path,
             "providers": ["codex", "claude", "cursor"], "nativeProviders": source == "global" ? ["codex", "cursor"] : [],
             "project": root.appendingPathComponent("Storefront").path,
             "aliases": source == "global" ? ["/linked/other-name/SKILL.md"] : []]
        }
        var skills = [
            item("accessibility", "global", "Review keyboard navigation and screen reader support."),
            item("catchup", "builtin", "Summarize ongoing tasks and unresolved decisions."),
            item("changelog", "project", "Draft release notes from the commits since the last tag."),
            item("design-review", "claude", "Review screenshots against the design system.", enabled: false),
            item("documents", "codex", "Create, edit and format documents."),
            item("migration-guide", "home", "Prepare a migration checklist.", enabled: false, reason: "Unreadable SKILL.md"),
            item("performance", "cursor", "Compare startup timings across builds."),
            item("release-checklist", "custom", "Prepare distribution notes and verify published assets."),
            item("task-delivery", "builtin", "Verify completion evidence and attach results.")
        ]
        if namesakes {
            skills = ["east", "west"].map { region in
                let checkout = root.appendingPathComponent(region + "/Storefront")
                var skill = item("changelog", "project", "Prepare a changelog.")
                skill["project"] = checkout.path
                skill["path"] = checkout.appendingPathComponent(".agents/skills/changelog/SKILL.md").path
                skill["id"] = region
                return skill
            }
        }
        func catalog(warnings: [String] = []) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: [
                "skills": skills, "warnings": warnings,
                "notice": "Changes apply on next managed launch. Project skills apply in their own checkout."
            ])
            return String(decoding: data, as: UTF8.self)
        }
        list = try catalog()
        skills[0]["enabled"] = false
        disabled = try catalog()
        skills.append(item("local-tools", "custom", "Check development dependencies."))
        added = try catalog(warnings: ["One skill folder could not be read."])
    }
}

extension ExtensionSettingsTests {
    private func captureSkills(_ name: String, host: NSView) async throws {
        guard let path = ProcessInfo.processInfo.environment["MX_SKILLS_SCREENSHOTS"] else { return }
        try await Task.sleep(for: .milliseconds(250))
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let data = try #require(image.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
    }

    @Test func skillsSettingsFilterAndRejectStaleMutations() async throws {
        let fixture = try SkillsFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let peer = ExtensionSettingsPeer([.catalog(fixture.list), .rejected, .catalog(fixture.list)])
        let host = await peer.connect()
        let model = SkillsSettingsModel()
        await model.refresh(host: host)
        try #require(model.error == nil)
        #expect(model.catalog?.enabledCount == 7)
        #expect(model.visible.filter { $0.explicitOnly == true }.map(\.name) == ["release-checklist"])
        model.source = "Global"
        #expect(model.visible.map(\.name) == ["accessibility"])
        model.search = "  OTHER-name "
        #expect(model.visible.count == 1)
        model.search = "KEYBOARD"
        #expect(model.visible.count == 1)
        model.search = "unknown"
        #expect(model.visible.isEmpty)
        model.resetFilters()
        model.filter = .enabled
        #expect(model.visible.count == 7)
        model.filter = .unavailable
        #expect(model.visible.map(\.name) == ["migration-guide"])
        model.filter = .disabled
        #expect(model.visible.map(\.name) == ["design-review"])
        await model.update(.importSkill(fixture.root), host: host, expected: model.target)
        #expect(model.error == "Missing SKILL.md")
        #expect(model.catalog == nil)
        await model.refresh(host: host)
        let original = model.target
        await peer.advance()
        await host.refresh()
        await model.update(.setSkill("id-accessibility", false), host: host, expected: original)
        #expect(model.error?.contains("Refresh") == true)
        #expect(model.catalog == nil)
        await model.update(.importSkill(fixture.file), host: host, expected: original)
        #expect(model.catalog == nil && !model.busy)
        #expect(await peer.kinds == ["skills", "import_skill", "skills"])
    }

    @Test func skillsReadOnlyAndUncertainChangesDoNotRetry() async throws {
        let fixture = try SkillsFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let peer = ExtensionSettingsPeer([.catalog(fixture.list), .uncertain, .catalog(fixture.disabled)])
        let host = await peer.connect()
        let model = SkillsSettingsModel()
        await model.refresh(host: host)
        let original = model.target
        await model.update(.setSkill("id-accessibility", false), host: host, expected: original)
        #expect(model.error?.contains("unconfirmed") == true && model.catalog == nil)
        await model.update(.setSkill("id-accessibility", false), host: host, expected: original)
        await model.refresh(host: host)
        #expect(model.catalog?.skills.first?.enabled == false)
        await peer.advance(readOnly: true)
        await host.refresh()
        await model.refresh(host: host)
        #expect(model.catalog == nil && model.target == nil)
        #expect(await peer.kinds == ["skills", "set_skill", "skills"])
    }

    @Test func skillsSettingsDistinguishSameNamedSkillsAndCheckouts() async throws {
        let fixture = try SkillsFixture(namesakes: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let peer = ExtensionSettingsPeer([.catalog(fixture.list), .saved, .catalog(fixture.disabled)])
        let host = await peer.connect()
        let model = SkillsSettingsModel()
        await model.refresh(host: host)
        let labels = model.checkoutLabels
        #expect(Set(labels.values).count == 2)
        #expect(labels.values.allSatisfy { $0.hasPrefix("Storefront · ") && !$0.contains("/") })
        model.search = "east"
        let selected = try #require(model.visible.first)
        #expect(selected.id == "east" && model.visible.count == 1)
        await model.update(.setSkill(selected.id, false), host: host, expected: model.target)
        let change = try extensionAction(await peer.calls[1])
        #expect(change["skill_id"] as? String == "east" && change["enabled"] as? Bool == false)
        #expect(model.error == nil)
        model.resetFilters()
        #expect(model.checkoutLabels == labels)
        #expect(model.visible.filter(\.enabled).map(\.id) == ["west"])
        model.filter = .disabled
        #expect(model.visible.map(\.id) == ["east"])
    }

    @Test func skillsSettingsToggleCopyAndImport() async throws {
        let fixture = try SkillsFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let peer = ExtensionSettingsPeer([.catalog(fixture.list), .saved, .catalog(fixture.disabled),
                                           .saved, .catalog(fixture.list),
                                           .catalog(##"{"document":"# Read this skill","references":[],"limited":false}"##),
                                           .saved, .catalog(fixture.added), .catalog(fixture.list)])
        let host = await peer.connect()
        let model = SkillsSettingsModel()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let view = HostedView(SkillsSettingsPane(host: host, model: model, pasteboard: board, chooseSkill: { fixture.file })
            .environment(\.accessibilityEnabled, true)
            .buttonStyle(AstraButtonStyle()).astraPanel().font(.astra(size: 14)), width: 970, height: 660)
        defer { view.close() }
        view.window.appearance = NSAppearance(named: .aqua)
        try await view.wait(for: "skill catalog") { model.catalog != nil || model.error != nil }
        try #require(model.error == nil)
        try await captureSkills("skills-light", host: view.host)
        try await view.wait(for: "global skill row") {
            view.views(NSScrollView.self).contains { $0.bounds.height > 500 }
        }
        let list = try #require(view.views(NSScrollView.self).max(by: { $0.bounds.height < $1.bounds.height }))
        let frame = list.convert(list.bounds, to: view.host)
        #expect(frame.height > 500)
        let rowY = frame.minY + 22
        try view.click(CGPoint(x: frame.maxX - 37, y: rowY))
        try await view.wait(for: "disabled global skill") { model.catalog?.skills.first?.enabled == false }
        // Let SwiftUI re-enable the control after the host request.
        try await Task.sleep(for: .milliseconds(80))
        try view.click(CGPoint(x: frame.maxX - 37, y: rowY))
        try await view.wait(for: "enabled global skill") { model.catalog?.skills.first?.enabled == true }
        #expect(view.window.attachedSheet == nil)
        #expect(await peer.kinds == ["skills", "set_skill", "skills", "set_skill", "skills"])
        try view.click(CGPoint(x: frame.minX + 48, y: rowY))
        try await view.wait(for: "skill viewer") { view.window.attachedSheet?.contentView != nil }
        let sheet = try #require(view.window.attachedSheet?.contentView)
        try await view.wait(for: "skill path button") { skillTestButton("copy-path", in: sheet) != nil }
        #expect(!view.views(NSTextField.self).contains { $0.stringValue.contains(fixture.root.path) })
        view.window.appearance = NSAppearance(named: .darkAqua)
        try await captureSkills("skills-details-dark", host: sheet)
        #expect(board.string(forType: .string) == nil)
        try #require(skillTestButton("copy-path", in: sheet)?.accessibilityPerformPress?() == true)
        try await view.wait(for: "global skill path") { board.string(forType: .string) == fixture.global.path }
        try #require(skillTestButton("skill-viewer-close", in: sheet)?.accessibilityPerformPress?() == true)
        try await view.wait(for: "closed viewer") { view.window.attachedSheet == nil }
        model.search = "keyboard"
        try #require(skillTestButton("skills-add", in: view.host)?.accessibilityPerformPress?() == true)
        try await view.wait(for: "imported skill") { model.catalog?.skills.count == 10 }
        #expect(model.search == "keyboard" && model.catalog?.warnings.count == 1)
        let change = try extensionAction(await peer.calls[6])
        #expect(change["kind"] as? String == "import_skill" && change["path"] as? String == fixture.file.path)
        #expect(try String(contentsOf: fixture.file, encoding: .utf8) == "Existing skill")

        let compact = HostedView(SkillsSettingsPane(host: host).buttonStyle(AstraButtonStyle()).astraPanel(),
                                 width: 535, height: 340)
        defer { compact.close() }
        try await compact.wait(for: "compact catalog") {
            compact.views(NSScrollView.self).contains { $0.bounds.height > 120 }
        }
        try await captureSkills("skills-compact", host: compact.host)
        let smallList = try #require(compact.views(NSScrollView.self).max(by: { $0.bounds.height < $1.bounds.height }))
        #expect(smallList.bounds.height > 120)
        #expect(smallList.bounds.width <= 535)
    }
}

extension ExtensionSettingsTests {
    /// Cross both Settings panes through the real pipe, with no provider session.
    @Test func privateSettingsRoundTripAndRestart() async throws {
        let environment = ProcessInfo.processInfo.environment
        let path = try #require(environment["MX_TEST_PRIVATE_HOST"]
            ?? environment["MX_MAC_TEST_BUNDLE"].map { $0 + "/Contents/MacOS/multplx-host" })
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        let home = root.appending(path: "Workspace")
        let user = root.appending(path: "user")
        let source = root.appending(path: "local-proof/SKILL.md")
        let instructions = "---\nname: local-proof\ndescription: Check the draft.\n---\nReview the draft."
        for dir in [root, home, user, source.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        defer { try? FileManager.default.removeItem(at: root) }
        try instructions.write(to: source, atomically: true, encoding: .utf8)
        let profile = #"{"mcpServers":{"fixture-ledger":{"type":"http","url":"https://example.invalid/ledger"}}}"#
        let profileFile = user.appending(path: ".claude.json")
        try profile.write(to: profileFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: profileFile.path)
        func connect() async throws -> NativeHostStore {
            #if DEBUG
            let transport = try NativeHostPipe(home: home, executable: URL(filePath: path).resolvingSymlinksInPath(),
                                               fixtureProfile: user)
            let host = NativeHostStore(home: home, transport: transport)
            await host.refresh()
            // Keep the disposable fixture mandatory. A release host rejects
            // --require-library-fixture before it opens the workspace.
            let received = host.snapshot
            let status = host.problem?.exitStatus.map { String($0) } ?? "unknown"
            let snapshot = try #require(received, """
                No private snapshot (exit \(status)). Use a signed fixture test bundle or set MX_TEST_PRIVATE_HOST
                to a debug multplx-host built with --features host-fixtures.
                """)
            let isolated = snapshot.agents.count == 1 && snapshot.main != nil && snapshot.projects.isEmpty
                && snapshot.providers.allSatisfy { $0.account == nil && $0.state != "connected" }
            try #require(isolated)
            return host
            #else
            throw WorkspaceFailure("Use SwiftPM debug tests and the controlled private host fixture.")
            #endif
        }

        let host = try await connect()
        let main = try #require(host.snapshot?.main)
        let skills = SkillsSettingsModel()
        await skills.refresh(host: host)
        try #require(skills.error == nil)
        await skills.update(.importSkill(source), host: host, expected: skills.target)
        try #require(skills.error == nil)
        let skill = try #require(skills.catalog?.skills.first { $0.name == "local-proof" })
        #expect(skill.path.isEmpty && skill.aliases.isEmpty && skill.enabled)
        let copy = try #require(ManagedSkill(skill))
        let request = ExtensionSettings.Preview(skillID: copy.id, revision: copy.revision, library: false, projectID: nil)
        let preview = try await ExtensionSettings.viewSkill(request, host: host, target: main.target)
        #expect(preview.document == instructions && preview.references.isEmpty && !preview.limited)
        await skills.begin(.edit, skill: copy, host: host, expected: skills.target)
        let review = try #require(skills.review)
        #expect(skills.draft == "Review the draft.")
        skills.draft = "Review the draft twice."
        await skills.confirm(review, host: host)
        let edited = try #require(skills.catalog?.skills.first { $0.id == skill.id })
        #expect(edited.revision != copy.revision && edited.description == skill.description)
        let invocation = try #require(edited.usableInvocation)
        #expect(invocation != skill.usableInvocation)
        var selection: String?
        skills.use(edited, host: host, expected: skills.target) { _, token, _ in selection = token }
        #expect(selection == invocation)
        await skills.update(.setSkill(skill.id, false), host: host, expected: skills.target)
        #expect(skills.error == nil)
        #expect(try String(contentsOf: source, encoding: .utf8) == instructions)

        let mcp = MCPSettingsModel()
        await mcp.refresh(host: host)
        try #require(mcp.error == nil)
        // A new workspace can already see externally managed integrations.
        // Compare the entire baseline, without printing provider metadata.
        let baseline = try #require(mcp.inventory)
        let original = baseline.servers
        let sourceCount = original.count
        let warningCount = baseline.warnings.count
        try #require(sourceCount == 1)
        try #require(warningCount == 0)
        let external = original[0]
        let initialMatches = external.name == "fixture-ledger" && external.sourceProvider == "claude"
            && external.origin == "provider" && !external.managed && !external.canEdit
            && external.projectID == nil && external.conversationID == nil
            && external.effective?.isEmpty == true
        try #require(initialMatches)
        func preservesSources(_ inventory: MCPInventory) -> Bool {
            inventory.servers.filter { !$0.managed } == original
        }
        mcp.show(.add)
        mcp.draft = MCPDraft(name: "team-docs", address: "https://example.invalid/mcp")
        mcp.review()
        await mcp.confirm(host: host)
        try #require(mcp.error == nil)
        let afterAdd = try #require(mcp.inventory)
        let keptAfterAdd = preservesSources(afterAdd)
        #expect(keptAfterAdd)
        try #require(afterAdd.servers.count == original.count + 1)
        let saved = try #require(afterAdd.servers.first { $0.managed })
        #expect(saved.name == "team-docs" && saved.managed)
        #expect(Set(saved.harnesses.map(\.harness)) == ["codex", "claude", "cursor"])
        let reviewed = try #require(host.snapshot)
        try await host.stopForQuit(target: main.target, cursor: reviewed.cursor)

        let reopened = try await connect()
        let restored = try #require(reopened.snapshot?.main)
        #expect(restored.target.ownerID != main.target.ownerID)
        await skills.refresh(host: reopened)
        let disabled = try #require(skills.catalog?.skills.first { $0.id == skill.id })
        #expect(!disabled.enabled && disabled.usableInvocation == nil)
        let savedCopy = try #require(ManagedSkill(disabled))
        await skills.begin(.edit, skill: savedCopy, host: reopened, expected: skills.target)
        #expect(skills.draft == "Review the draft twice.")
        skills.cancel()
        await skills.begin(.remove, skill: savedCopy, host: reopened, expected: skills.target)
        let removal = try #require(skills.review)
        await skills.confirm(removal, host: reopened)
        #expect(skills.catalog?.skills.contains { $0.id == disabled.id } == false)
        #expect(try String(contentsOf: source, encoding: .utf8) == instructions)
        await mcp.refresh(host: reopened)
        let afterRestart = try #require(mcp.inventory)
        let restoredInventory = afterRestart.servers == afterAdd.servers
        try #require(restoredInventory)
        let server = try #require(afterRestart.servers.first { $0.managed && $0.identity == saved.identity })
        #expect(server.revision == saved.revision)
        await mcp.edit(server, host: reopened)
        try #require(mcp.error == nil)
        #expect(mcp.draft.address == "https://example.invalid/mcp" && !mcp.draft.enableCodex)
        mcp.draft.address = "https://example.invalid/updated"
        mcp.review()
        await mcp.confirm(host: reopened)
        try #require(mcp.error == nil)
        let afterEdit = try #require(mcp.inventory)
        let keptAfterEdit = preservesSources(afterEdit)
        #expect(keptAfterEdit)
        try #require(afterEdit.servers.count == original.count + 1)
        let replacement = try #require(afterEdit.servers.first { $0.managed && $0.identity == saved.identity })
        #expect(replacement.revision != server.revision && replacement.codexEnabled == false)
        await mcp.edit(replacement, host: reopened)
        try #require(mcp.error == nil)
        #expect(mcp.draft.address == "https://example.invalid/updated")
        mcp.show(.list)
        mcp.show(.remove(replacement))
        await mcp.confirm(host: reopened)
        try #require(mcp.error == nil)
        let afterRemoval = try #require(mcp.inventory)
        let removed = !afterRemoval.servers.contains { $0.identity == replacement.identity }
        let restoredOriginal = afterRemoval.servers == original
        #expect(removed && restoredOriginal)
        try await verifyLocalDefinition(mcp, host: reopened, baseline: original)
        #expect(try String(contentsOf: profileFile, encoding: .utf8) == profile)
        let reviewedAfterRestart = try #require(reopened.snapshot)
        try await reopened.stopForQuit(target: restored.target, cursor: reviewedAfterRestart.cursor)
    }
}

extension ExtensionSettingsTests {
    @Test func reviewedSkillsUseTheSelectedConversationWithoutChangingAccess() async throws {
        let id = String(repeating: "a", count: 64), revision = String(repeating: "b", count: 64)
        let invocation = "skill_\(id)_\(revision)_release"
        let peer = ExtensionSettingsPeer([.catalog("""
        {"skills":[{"id":"\(id)","name":"release","description":"Release notes",
        "source":"library","enabled":true,"available":true,"explicitOnly":true,
        "path":"","aliases":[],"providers":["codex"],"nativeProviders":[],
        "reason":"","invocation":"\(invocation)"}],"warnings":[],"notice":""}
        """)])
        let host = await peer.connect()
        defer { try? FileManager.default.removeItem(at: host.home) }
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        let model = SkillsSettingsModel()
        await model.refresh(host: host)
        let skill = try #require(model.visible.first)
        #expect(skill.usableInvocation == invocation)
        #expect(ManagedSkill(skill) == nil)
        #expect(skill.sourceLabel == "Library")
        await model.update(.setSkill(id, false), host: host, expected: model.target)
        let main = try #require(host.snapshot?.main)
        let worker = try #require(host.snapshot?.agents.first { $0.id == "child" })
        let primaryDraft = controller.drafts.drafts(for: main.target).current
        let workerDraft = controller.drafts.drafts(for: worker.target).current
        try controller.prepareSkill(name: skill.name, invocation: invocation, expected: worker.target)
        #expect(workerDraft.attachments.map(\.reference) == [invocation])
        #expect(primaryDraft.attachments.isEmpty)
        await peer.advance()
        await host.refresh()
        #expect(throws: ChatFailure.self) {
            try controller.prepareSkill(name: skill.name, invocation: invocation, expected: worker.target)
        }
        #expect(await peer.kinds == ["skills"])
    }
}
