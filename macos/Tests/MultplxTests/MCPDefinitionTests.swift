import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

private let savedWorkspace = """
{"servers":[{"id":"profile","managed":true,"source":"Multplx","origin":"settings","transport":"http",
 "revision":"r1","name":"reports","codexEnabled":true,"tools":[],
 "harnesses":[{"harness":"codex","status":"configured","detail":""}]}],"warnings":[]}
"""
private let workspaceDefinition = """
{"revision":"r1","name":"reports","transport":"http","url":"https://old.invalid/reports","targets":["codex"]}
"""
private let savedCommand = """
{"servers":[{"id":"lib","library_id":"lib","managed":false,"source":"Local command","source_provider":"multplx",
 "origin":"local","transport":"stdio","name":"run-report","revision":"old","providers":["claude"],
 "roles":["reviewer"],"conversation_id":"child","tools":[],
 "harnesses":[{"harness":"claude","status":"configured","detail":""}]}],"warnings":[]}
"""
private let commandDefinition = """
{"revision":"old","name":"run-report","command":"example","args":["old.js"],"cwd":"/private/example",
 "env_vars":["ZONE"],"providers":["claude"],"roles":["reviewer"],"conversation_id":"child",
 "enabled":true,"autostart":true}
"""
private let commandPreview = """
{"items":[{"id":"lib","revision":"preview","name":"run-report","source":"multplx","kind":"mcp",
 "local_stdio":true,"disabled":false,"manual":true,"environment":["ZONE"],"source_values":true,
 "warnings":[],"detail":"example next.js","summary":"Local command","conflicts":[],"incompatible":{},
 "providers":[],"roles":[],"enabled":false,"changed":false,"saved_enabled":false,"imported":false}],"warnings":[]}
"""

extension ExtensionSettingsTests {
    @Test(arguments: [true, false])
    func mcpScrollableServerFormKeepsTheTrailingControlsVisible(remote: Bool) async throws {
        let peer = ExtensionSettingsPeer([.catalog(savedCommand)])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        model.show(.add)
        model.draft = MCPDraft(name: "reports", remote: remote, address: "url-missing",
                               command: "example", arguments: [.init("one"), .init("two")])
        let view = HostedView(MCPSettingsPane(model: model, host: host).astraPanel().padding(16)
            .workspaceScale(remote ? 1 : 1.3).frame(width: 600, height: 500), width: 600, height: 500)
        defer { view.close() }
        if remote {
            model.review()
            try #require(model.error != nil)
        }
        try await view.wait(for: "MCP form with a vertical scroll track") {
            view.host.layoutSubtreeIfNeeded()
            guard let scroll = view.views(NSScrollView.self).first,
                  let bar = scroll.verticalScroller as? AstraScroller else { return false }
            return !bar.isHidden && (scroll.documentView?.frame.height ?? 0) > scroll.contentView.bounds.height
        }
        let scroll = try #require(view.views(NSScrollView.self).first)
        let document = try #require(scroll.documentView)
        let clip = scroll.contentView
        #expect(document.frame.width <= clip.bounds.width + 1)
        #expect(abs(clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 100, dy: 0)).minX) < 1)
    }

    @Test func mcpCloseBeforeActivationTaskStartsRequiresOneNewReview() async throws {
        let off = savedWorkspace.replacingOccurrences(of: #""codexEnabled":true"#, with: #""codexEnabled":false"#)
        let review = #"{"revision":"r1.http","url":"https://old.invalid/reports"}"#
        let peer = ExtensionSettingsPeer([.catalog(off), .catalog(review), .saved, .catalog(savedWorkspace)])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        let server = try #require(model.inventory?.servers.first)
        // No suspension between the button action, dismissal and reopening.
        let old = try #require(model.enqueueReview(.changeCodex(server), host: host))
        model.close()
        model.active = true
        await old.value
        try #require(model.browsing && model.error == nil)
        try #require(await peer.kinds == ["mcp"])
        let fresh = try #require(model.enqueueReview(.changeCodex(server), host: host))
        await fresh.value
        await model.confirm(host: host)
        #expect(model.browsing && model.inventory?.servers.first?.codexEnabled == true)
        #expect(await peer.kinds == ["mcp", "review_mcp", "set_mcp_enabled", "mcp"])
    }

    @Test func mcpQueuedEditorAndLocalPreviewRespectNavigationBeforeDispatch() async throws {
        let peer = ExtensionSettingsPeer([.catalog(savedCommand), .catalog(commandDefinition), .catalog(commandPreview)])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        let server = try #require(model.inventory?.servers.first)
        let old = try #require(model.enqueueReview(.edit(server), host: host))
        model.revealList()
        let fresh = try #require(model.enqueueReview(.edit(server), host: host))
        await old.value
        await fresh.value
        try #require(model.draft.editing == server && !model.busy)
        model.draft.arguments = [.init("next.js")]
        let preview = try #require(model.enqueueReview(.local, host: host))
        model.close()
        model.active = true
        await preview.value
        guard case .add = model.screen else {
            Issue.record("Closing Settings should retain the editor without opening a confirmation")
            return
        }
        try #require(await peer.kinds == ["mcp", "library_read_local"])
        let retry = try #require(model.enqueueReview(.local, host: host))
        await retry.value
        guard case .confirmLocal(let value) = model.screen else {
            Issue.record("Expected one new review to present the retained draft")
            return
        }
        #expect(value.editing == server && !model.approveEnvironment)
        #expect(await peer.kinds == ["mcp", "library_read_local", "library_preview_edit_local"])
    }

    enum MCPReviewChange: CaseIterable, Sendable { case close, account, turn }

    @Test(arguments: MCPReviewChange.allCases)
    func mcpLateActivationReviewRequiresFreshIntent(_ change: MCPReviewChange) async throws {
        let off = savedWorkspace.replacingOccurrences(of: #""codexEnabled":true"#, with: #""codexEnabled":false"#)
            .replacingOccurrences(of: #""warnings":[]"#, with: #""warnings":[],"native_observed_at":{"codex":100}"#)
        let review = #"{"revision":"r1.http","url":"https://old.invalid/reports"}"#
        let peer = ExtensionSettingsPeer([.catalog(off), .catalog(review), .catalog(off), .catalog(review),
                                          .saved, .catalog(savedWorkspace)], discoveryAccount: "first")
        let host = await peer.connect()
        let model = MCPSettingsModel()
        model.milliseconds = { 101 }
        await model.refresh(host: host)
        let original = try #require(model.inventory?.servers.first)
        await peer.beforeNextSettingsReply {
            #expect(model.busy)
            switch change {
            case .close:
                model.close()
                model.active = true
            case .account:
                await peer.switchAccount("second")
                await host.refresh()
                await model.synchronize(host: host)
            case .turn:
                // The reply can also arrive before the pane observes the new target.
                await peer.advance()
                await host.refresh()
            }
        }
        await model.reviewCodex(original, host: host)
        try #require(model.browsing && model.error == nil)
        if case .close = change { await model.checkFiles(host: host) }
        else { await model.synchronize(host: host) }
        try #require(model.editable(host))
        let current = try #require(model.inventory?.servers.first)
        await model.reviewCodex(current, host: host)
        guard case .changeCodex(_, let evidence) = model.screen, evidence?.validates(current) == true else {
            Issue.record("Expected a fresh activation review")
            return
        }
        try #require(await peer.kinds == ["mcp", "review_mcp", "mcp", "review_mcp"])
        await peer.beforeNextSettingsReply {
            model.close()
            #expect(model.busy)
        }
        await model.confirm(host: host)
        #expect(model.browsing && model.error == nil && model.inventory?.servers.first?.codexEnabled == true)
        #expect(await peer.kinds == ["mcp", "review_mcp", "mcp", "review_mcp", "set_mcp_enabled", "mcp"])
    }

    @Test func mcpEditingTheDraftRetiresOnlyItsOldReview() async throws {
        let peer = ExtensionSettingsPeer([.catalog(savedCommand), .catalog(commandDefinition),
                                          .rejected, .catalog(commandPreview)])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        let server = try #require(model.inventory?.servers.first)
        await model.edit(server, host: host)
        model.draft.arguments = [.init("bad.js")]
        await model.reviewLocal(host: host)
        try #require(model.error != nil)
        model.draft.arguments[0].value = "next.js"
        #expect(model.error == nil)
        await peer.beforeNextSettingsReply { model.draft.command = "changed" }
        await model.reviewLocal(host: host)
        guard case .add = model.screen else {
            Issue.record("A delayed review must not authorize the next edit")
            return
        }
        #expect(model.draft.command == "changed" && model.error == nil && !model.busy)
    }

    @Test func mcpSupersededEditErrorAndLocalPreviewCannotReplaceCurrentIntent() async throws {
        let peer = ExtensionSettingsPeer([.catalog(savedCommand), .rejected, .catalog(commandDefinition),
                                          .catalog(commandPreview), .catalog(commandPreview)])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        let server = try #require(model.inventory?.servers.first)
        await peer.beforeNextSettingsReply {
            model.close()
            model.active = true
            await model.edit(server, host: host)
        }
        await model.edit(server, host: host)
        try #require(model.error == nil && model.draft.editing == server && !model.busy)
        model.draft.arguments = [.init("next.js")]
        await peer.beforeNextSettingsReply { model.revealList() }
        await model.reviewLocal(host: host)
        try #require(model.browsing && model.suspendedDraft?.editing == server)
        model.show(.add)
        #expect(model.draft.arguments.first?.value == "next.js" && !model.approveEnvironment)
        await model.reviewLocal(host: host)
        guard case .confirmLocal = model.screen else {
            Issue.record("Expected an explicit local review after resuming the draft")
            return
        }
        #expect(await peer.kinds == ["mcp", "library_read_local", "library_read_local",
                                    "library_preview_edit_local", "library_preview_edit_local"])
    }

    @Test func mcpEditWorkspacePostsReviewedReplacementAndClearsActivation() async throws {
        let updated = savedWorkspace.replacingOccurrences(of: "r1", with: "r2")
            .replacingOccurrences(of: "\"codexEnabled\":true", with: "\"codexEnabled\":false")
        let peer = ExtensionSettingsPeer([.catalog(savedWorkspace), .catalog(workspaceDefinition), .saved, .catalog(updated)])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        let original = try #require(model.inventory?.servers.first)
        await model.edit(original, host: host)
        #expect(model.draft.address == "https://old.invalid/reports" && !model.draft.enableCodex)
        #expect(model.draft.targets == [.codex] && model.draft.workspaceSettings)
        model.draft.address = "https://new.invalid/reports"
        model.review()
        #expect(await peer.kinds == ["mcp", "read_mcp"])
        model.draft.address = "https://unreviewed.invalid"
        await model.confirm(host: host)
        try #require(await peer.kinds == ["mcp", "read_mcp", "edit_mcp", "mcp"])
        let action = try extensionAction(await peer.calls[2])
        #expect(action["name"] as? String == "reports" && action["revision"] as? String == "r1")
        let payload = try #require(action["server"] as? [String: Any])
        #expect(payload["url"] as? String == "https://new.invalid/reports")
        #expect(payload["enable_codex"] == nil && payload["targets"] as? [String] == ["codex"])
        #expect(model.inventory?.servers.first?.codexEnabled == false && model.expandedID == "profile")
    }

    @Test func mcpEditLocalResetsConsentAndBindsOriginalAndPreviewRevisions() async throws {
        let updated = savedCommand.replacingOccurrences(of: "old", with: "new")
            .replacingOccurrences(of: "configured", with: "disabled")
        let peer = ExtensionSettingsPeer([.catalog(savedCommand), .catalog(commandDefinition), .catalog(commandPreview),
                                          .saved, .catalog(updated)])
        let host = await peer.connect()
        host.toolDiscovery.mcpFocus = "lib"
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        #expect(model.expandedID == "lib" && model.search == "run-report")
        let server = try #require(model.inventory?.servers.first)
        await model.edit(server, host: host)
        #expect(model.draft.usesLibrary && !model.draft.autostart && !model.draft.enableLocal)
        #expect(model.draft.environment == "ZONE" && model.draft.audience.conversationID == "child")
        model.draft.arguments = [.init("next.js")]
        await model.reviewLocal(host: host)
        if case .confirmLocal(let review) = model.screen {
            #expect(!review.requiresApproval && !review.choice.enabled)
        } else {
            Issue.record("Expected the reviewed local replacement")
            return
        }
        model.draft.command = "unreviewed"
        await model.confirm(host: host)
        try #require(await peer.kinds == ["mcp", "library_read_local", "library_preview_edit_local", "library_edit_local", "mcp"])
        let calls = await peer.calls
        let read = try extensionAction(calls[1])
        let preview = try extensionAction(calls[2])
        let save = try extensionAction(calls[3])
        for action in [read, preview, save] {
            #expect(action["id"] as? String == "lib" && action["revision"] as? String == "old")
        }
        #expect((preview["server"] as? NSDictionary)?.isEqual(to: save["server"] as? [String: Any] ?? [:]) == true)
        let choice = try #require(save["choice"] as? [String: Any])
        #expect(choice["revision"] as? String == "preview")
        #expect(choice["providers"] as? [String] == ["claude"] && choice["roles"] as? [String] == ["reviewer"])
        #expect(choice["conversation_id"] as? String == "child")
        for key in ["enabled", "approve_environment", "autostart"] { #expect(choice[key] as? Bool == false) }
        #expect(model.index?.rows.first?.summary == "Disabled")
    }

    @Test func mcpEditLocalRequiresFreshApprovalWhenEnabled() async throws {
        let peer = ExtensionSettingsPeer([.catalog(savedCommand), .catalog(commandDefinition), .catalog(commandPreview)])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        let server = try #require(model.inventory?.servers.first)
        await model.edit(server, host: host)
        model.draft.enableLocal = true
        model.draft.arguments = [.init("next.js")]
        await model.reviewLocal(host: host)
        await model.confirm(host: host)
        #expect(await peer.kinds == ["mcp", "library_read_local", "library_preview_edit_local"])
        #expect(!model.approveEnvironment && model.error == nil)
        model.show(.list)
        #expect(model.draft.editing == nil && model.draft.command.isEmpty)
    }

    @Test func mcpEditRefusesProviderAndOrganizationRowsAndStaleDefinitions() async throws {
        for source in ["organization", "provider", "application", "plugin", "library"] {
            let json = savedCommand.replacingOccurrences(of: "\"origin\":\"local\"", with: "\"origin\":\"\(source)\"")
            let server = try #require(JSONDecoder().decode(MCPInventory.self, from: Data(json.utf8)).servers.first)
            #expect(!server.canEdit && !server.canManageSettings)
        }
        let stale = workspaceDefinition.replacingOccurrences(of: "r1", with: "r0")
        let peer = ExtensionSettingsPeer([.catalog(savedWorkspace), .catalog(stale)])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        let server = try #require(model.inventory?.servers.first)
        await model.edit(server, host: host)
        #expect(model.browsing && model.error != nil && model.draft.address.isEmpty)
        #expect(await peer.kinds == ["mcp", "read_mcp"])
    }

    @Test func mcpPassiveFileReadNeverStartsDiscoveryOrInterruptsEditAndExplicitRefreshBypassesCache() async throws {
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        let fresh = savedWorkspace.replacingOccurrences(of: "\"warnings\":[]", with: "\"warnings\":[],\"native_observed_at\":{\"codex\":\(now)}")
        let peer = ExtensionSettingsPeer([.catalog(fresh), .catalog(savedCommand), .catalog(savedWorkspace),
                                          .saved, .catalog(savedWorkspace)], discoveryAccount: "test")
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.synchronize(host: host)
        model.show(.add)
        await model.checkFiles(host: host)
        #expect(await peer.kinds == ["mcp"])
        model.show(.list)
        await model.checkFiles(host: host)
        #expect(await peer.kinds == ["mcp", "mcp"])
        #expect(model.inventory?.servers.first?.name == "run-report")
        await model.refresh(host: host, explicit: true)
        try await waitForSettings { model.discovering.isEmpty && !model.loading }
        #expect(await peer.kinds == ["mcp", "mcp", "mcp_refresh", "discovery", "mcp"])
    }
}

private let nativeRow = """
{"id":"provider","library_id":"native-service","origin":"organization","name":"Reporting",
 "source":"Organization managed","source_provider":"codex","transport":"native","managed":false,
 "tools":["verified"],"pending_tools":["verified","planned","sk-secret"],"pending_tool_count":3,
 "live_chats":["main"],"assignments":[
    {"roles":["reviewer"],"enabled":true,"excluded":false,"suspended":false},
    {"project_id":"books","roles":["implementer"],"enabled":false,"excluded":true,"suspended":false}],
 "harnesses":[{"harness":"codex","status":"connected","detail":""}]}
"""

extension ExtensionSettingsTests {
    @Test func mcpNativeRetryIsProviderScopedAndDoesNotGrantAccess() async throws {
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        let data = "{\"servers\":[\(nativeRow)],\"warnings\":[],\"native_observed_at\":{\"codex\":\(now)}}"
        let peer = ExtensionSettingsPeer([.catalog(data), .saved, .catalog(data)], discoveryAccount: "test")
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.synchronize(host: host)
        let row = try #require(model.index?.rows.first)
        #expect(row.tools == ["verified"] && row.pendingTools == ["planned"])
        #expect(row.server.liveChats == ["main"] && row.matches("planned") && !row.matches("secret"))
        #expect(row.server.discoveryProvider == "codex" && !row.server.canEdit)
        await model.edit(row.server, host: host)
        #expect(await peer.kinds == ["mcp"])
        model.retryDiscovery(row.server, host: host)
        model.retryDiscovery(row.server, host: host)
        try await waitForSettings { model.discovering.isEmpty && !model.loading }
        try #require(await peer.kinds == ["mcp", "discovery", "mcp"])
        let discovery = await peer.calls[1]
        let frame = try #require(JSONSerialization.jsonObject(with: discovery) as? [String: Any])
        #expect(frame["installed_only"] as? Bool == true && frame["provider"] as? String == "codex")
    }

    @Test func mcpProjectAssignmentNavigatesToCorrectScope() async throws {
        let json = "{\"servers\":[\(nativeRow)],\"warnings\":[]}"
        let inventory = try JSONDecoder().decode(MCPInventory.self, from: Data(json.utf8))
        let index = await MCPIndex.build(inventory, projects: [.init(id: "books", name: "Accounting", path: "/private/fixture")])
        let row = try #require(index.rows.first)
        let detail = try #require(row.assignments.first { $0.id == "books" })
        #expect(detail.label == "Accounting · Excluded · Implementer")
        #expect(row.matches("Accounting") && !row.matches("private"))
        var item, project: String?
        let card = MCPServerCard(row: row, expanded: true, busy: false, toggle: {},
                                 changeCodex: { _ in }, remove: { _ in },
                                 openLibrary: { item = $0; project = $1 })
        let view = HostedView(card.environment(\.accessibilityEnabled, true).astraPanel(), width: 480, height: 680)
        defer { view.close() }
        let label = "Manage access · " + detail.label
        try await view.wait(for: "access disclosure") { view.widgetElements().contains { $0.label == "Access & source" } }
        try await view.pressWidget("Access & source")
        try await view.wait(for: "project link") { view.widgetElements().contains { $0.label == label } }
        try await view.pressWidget(label)
        try await view.wait(for: "selected assignment scope") { item == "native-service" && project == "books" }
    }
}

extension ExtensionSettingsTests {
    /// Exercise the same workspace command owner as a conversational registration.
    /// No server is started, no credentials are supplied and no account is needed.
    func verifyLocalDefinition(_ model: MCPSettingsModel, host: NativeHostStore,
                               baseline: [MCPInventory.Server]) async throws {
        model.show(.add)
        model.draft = MCPDraft(name: "local-check", remote: false, command: "cat",
                               audience: LibraryAudience(destinations: ["claude"], recipients: ["reviewer"]))
        await model.reviewLocal(host: host)
        try #require(model.error == nil)
        await model.confirm(host: host)
        try #require(model.error == nil)
        let saved = try #require(model.inventory?.servers.first { $0.name == "local-check" })
        let id = try #require(saved.libraryID)
        #expect(saved.canEditLocal && !saved.canManageSettings)
        await model.edit(saved, host: host)
        try #require(model.error == nil)
        #expect(!model.draft.enableLocal && !model.draft.autostart)
        model.draft.arguments = [.init("-n")]
        model.draft.enableLocal = true
        await model.reviewLocal(host: host)
        try #require(model.error == nil)
        await model.confirm(host: host)
        try #require(model.error == nil)
        let edited = try #require(model.inventory?.servers.first { $0.libraryID == id })
        #expect(edited.revision != saved.revision && edited.providers == ["claude"] && edited.roles == ["reviewer"])
        await model.edit(edited, host: host)
        try #require(model.error == nil)
        #expect(model.draft.arguments.map(\.value) == ["-n"])
        model.show(.list)

        let library = LibraryModel()
        await library.scan(host: host)
        try #require(library.error == nil)
        let command = try #require(library.item(id: id))
        await library.disable(command, host: host)
        try #require(library.error == nil)
        await model.checkFiles(host: host)
        let row = try #require(model.index?.rows.first { $0.server.libraryID == id })
        #expect(row.summary == "Disabled")
        let disabled = try #require(library.item(id: id))
        library.removing = disabled
        await library.remove(host: host)
        try #require(library.error == nil)
        await model.checkFiles(host: host)
        let originalRestored = model.inventory?.servers == baseline
        #expect(originalRestored)
    }
}
