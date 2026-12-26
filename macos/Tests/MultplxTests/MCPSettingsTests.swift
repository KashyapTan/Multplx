import SwiftUI
import Testing
@testable import Multplx

private let inventoryFixture = """
{"servers":[
 {"name":"team-docs","transport":"http","source":"Multplx","managed":true,"revision":"r1","tools":[],"harnesses":[
  {"harness":"codex","status":"configured","detail":""},
  {"harness":"claude","status":"configured","detail":"Restart existing sessions to apply changes."},
  {"harness":"cursor","status":"configured","detail":"Restart existing sessions to apply changes."}]},
 {"name":"local-search","transport":"stdio","source":"Claude","managed":false,"tools":[],"harnesses":[
  {"harness":"claude","status":"configured","detail":""}]}
],"warnings":[]}
"""

private let emptyInventory = #"{"servers":[],"warnings":[]}"#

@Test func mcpSettingsDoNotInferLiveStatusFromTools() throws {
    let raw = inventoryFixture.replacingOccurrences(of: #""tools":[]"#, with:
        #""tools":["read","query","read","sk-secret","/private/file"]"#)
    let inventory = try JSONDecoder().decode(MCPInventory.self, from: Data(raw.utf8))
    let row = try #require(inventory.rows.first)
    #expect(row.summary == "Configured")
    #expect(row.tools == ["query", "read"])
    #expect(row.matches("QUERY") && row.matches("Codex"))
    #expect(!row.matches("secret"))
    #expect(MCPServerRow.status("connected") == "Connected at refresh")
}

@Test func mcpSettingsValidateAndSeparateTransportInputs() throws {
    func payload(_ value: MCPDraft) throws -> [String: Any] {
        let decoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value.request(existing: [])))
        return try #require(decoded as? [String: Any])
    }
    var draft = MCPDraft(name: "team-docs", address: "https://example.invalid/mcp", command: "/opt/local tool",
                         arguments: [.init("--arg"), .init("a b")])
    #expect(throws: WorkspaceFailure.self) { try draft.request(existing: ["Team_Docs"]) }
    for address in ["http://example.invalid", "https://user:password@example.invalid",
                    "https://example.invalid?secret", "https://example.invalid/#fragment"] {
        draft.address = address
        #expect(throws: WorkspaceFailure.self) { try draft.request(existing: []) }
    }
    draft.address = "http://localhost:8080/mcp"
    let http = try payload(draft)
    #expect(http["command"] == nil && http["args"] == nil)
    #expect(http["targets"] as? [String] == ["codex", "claude", "cursor"])
    draft.remote = false
    draft.targets = [.cursor]
    let local = try payload(draft)
    #expect(local["url"] == nil)
    #expect(local["command"] as? String == draft.command)
    #expect(local["args"] as? [String] == draft.arguments.map(\.value))
    #expect(local["targets"] as? [String] == ["cursor"])
    draft.targets = []
    #expect(throws: WorkspaceFailure.self) { try draft.request(existing: []) }
    draft.targets = [.codex]
    for command in ["", "tool", "abc --arg", "${HOME}/bin", "tool\n"] {
        draft.command = command
        #expect(throws: WorkspaceFailure.self) { try draft.request(existing: []) }
    }
    draft.command = "/private/test"
    for name in ["", "bad name", "Multplx-status", "/a", String(repeating: "x", count: 65)] {
        draft.name = name
        #expect(throws: WorkspaceFailure.self) { try draft.request(existing: []) }
    }
}

extension ExtensionSettingsTests {
    private func captureMCP(_ name: String, _ host: NSView) async throws {
        guard let path = ProcessInfo.processInfo.environment["MX_MCP_SCREENSHOTS"] else { return }
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let data = try #require(image.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
    }

    @Test func mcpToolHintsFollowTheCodexObservationAtRefresh() async throws {
        func row(_ status: String, _ detail: String, tools: [String] = [],
                 provider: String = "codex", enabled: Bool? = true) -> MCPServerRow {
            MCPServerRow(server: .init(name: "team-docs", transport: "http", source: "Multplx",
                managed: true, revision: "r1", harnesses: [.init(harness: provider, status: status, detail: detail)],
                tools: tools, codexEnabled: enabled))
        }
        let idle = row("configured", "Enabled for a new Codex session. No active connection confirmed.")
        let connected = "Connected in the active Codex session."
        let active = row("connected", connected, tools: ["read", "search"])
        let empty = row("connected", connected, tools: ["sk-secret"])
        let failed = row("failed", "Unavailable in the active Codex session.")
        let off = row("configured", "Not enabled for Codex sessions.", enabled: false)
        let saved = row("configured", "Saved configuration only. No verified runtime connection is available.",
                        provider: "cursor", enabled: nil)
        #expect(idle.summary == "Enabled" && idle.emptyToolsHint == "Refresh during a Codex turn to see available tools.")
        #expect(active.tools == ["read", "search"] && active.emptyToolsHint == nil)
        #expect(empty.tools.isEmpty && empty.emptyToolsHint == "No tool names to display.")
        #expect(failed.summary == "Needs attention" && failed.emptyToolsHint == nil)
        #expect(off.summary == "Off in Codex" && off.emptyToolsHint == nil)
        #expect(saved.summary == "Configured" && saved.emptyToolsHint == nil)
        guard ProcessInfo.processInfo.environment["MX_MCP_SCREENSHOTS"] != nil else { return }
        for (name, sample) in [("idle", idle), ("active", active), ("empty", empty), ("failed", failed),
                               ("off", off), ("saved", saved)] {
            let card = MCPServerCard(row: sample, expanded: true, busy: false, toggle: {}, changeCodex: { _ in }, remove: { _ in })
            let pane = ScrollView { card.buttonStyle(AstraButtonStyle()).astraCard() }.padding(12).astraPanel()
            let view = HostedView(pane, width: 360, height: 310)
            defer { view.close() }
            view.window.appearance = NSAppearance(named: name == "active" ? .darkAqua : .aqua)
            try await captureMCP("server-" + name, view.host)
        }
    }

    @Test func mcpSettingsClickReviewAndApplyInDisposableHome() async throws {
        let updated = inventoryFixture.replacingOccurrences(of: "team-docs", with: "calendar")
        let peer = ExtensionSettingsPeer([.catalog(inventoryFixture), .saved, .catalog(updated), .saved,
                                           .catalog(inventoryFixture), .catalog(inventoryFixture), .lost])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        func pane(_ model: MCPSettingsModel) -> some View {
            MCPSettingsPane(model: model, host: host)
                .buttonStyle(AstraButtonStyle()).font(.astra(size: 14)).padding(24).astraPanel()
                .environment(\.accessibilityEnabled, true)
        }
        let view = HostedView(pane(model), width: 924, height: 768)
        defer { view.close() }
        view.window.appearance = NSAppearance(named: .aqua)
        try await view.wait(for: "MCP list") { model.inventory != nil || model.error != nil }
        try #require(model.error == nil)
        #expect(await peer.kinds == ["mcp"])
        try await view.wait(for: "search field") { view.views(NSTextField.self).contains { $0.isEditable } }
        try await captureMCP("light", view.host)
        let first = try #require(model.visibleRows.first)
        try await view.clickButton("\(first.name). \(first.source). \(first.summary)")
        try await view.wait(for: "server preview") { model.expanded == 0 && view.window.attachedSheet != nil }
        view.window.appearance = NSAppearance(named: .darkAqua)
        try await captureMCP("dark", try #require(view.window.attachedSheet?.contentView))
        model.expandedID = nil
        try await view.wait(for: "dismissed preview") { view.window.attachedSheet == nil }
        try await view.clickButton("Add server")
        try await view.wait(for: "MCP form") {
            if case .add = model.screen { return true }
            return false
        }
        model.draft = MCPDraft(name: "calendar", address: "https://example.invalid/mcp")
        try await view.wait(for: "server name") { view.views(NSTextField.self).contains { $0.stringValue == "calendar" } }
        try await captureMCP("add", view.host)
        try await view.clickButton("Review")
        try await view.wait(for: "MCP review") {
            if case .confirmAdd = model.screen { return true }
            return false
        }
        try await captureMCP("review", view.host)
        #expect(await peer.kinds == ["mcp"])
        try await Task.sleep(for: .milliseconds(60))
        try await view.clickButton("Add server")
        try await view.wait(for: "add and refresh") { model.result == "Added calendar." && !model.busy }
        let request = try extensionAction(await peer.calls[1])
        let serverBody = try #require(request["server"] as? [String: Any])
        #expect(serverBody["name"] as? String == "calendar")
        let server = try #require(model.inventory?.servers.first)
        model.show(.remove(server))
        await model.confirm(host: host)
        let removed = try extensionAction(await peer.calls[3])
        #expect(removed as? [String: String] == ["kind": "remove_mcp", "name": "calendar", "revision": "r1"])
        #expect(await peer.kinds == ["mcp", "add_mcp", "mcp", "remove_mcp", "mcp"])

        let small = MCPSettingsModel()
        let compact = HostedView(pane(small), width: 565, height: 400)
        defer { compact.close() }
        try await compact.wait(for: "compact server list") { small.inventory != nil }
        try await captureMCP("compact", compact.host)
        #expect(compact.host.bounds.width <= 565)
        small.show(.add)
        small.draft = MCPDraft(name: "local-docs", remote: false, command: "/private/test/server",
                               arguments: [.init("--root"), .init("/private/docs")])
        try await compact.wait(for: "local server form") {
            compact.views(NSTextField.self).contains { $0.stringValue == "local-docs" }
        }
        #expect(!compact.views(NSTextField.self).contains { $0.stringValue.contains("/private/") })
        try await captureMCP("local", compact.host)
        await model.refresh(host: host)
        #expect(model.error != nil && model.inventory == nil)
        #expect(model.error?.contains("fixture-secret") == false)
    }

    @Test func mcpSettingsExpandedLocalReviewSavesOnceAndReopens() async throws {
        let inventory = inventoryFixture.replacingOccurrences(of: "team-docs", with: "local-proof")
            .replacingOccurrences(of: "http", with: "stdio")
        let peer = ExtensionSettingsPeer([.catalog(emptyInventory), .saved, .catalog(inventory), .catalog(inventory)])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        model.show(.add)
        model.draft = MCPDraft(name: "local-proof", remote: false, command: "/private/inert",
                               arguments: [.init("--verbose"), .init("--verbose")], workspaceSettings: true)
        model.review()
        model.draft.arguments.removeAll()
        func pane(_ model: MCPSettingsModel) -> some View {
            MCPSettingsPane(model: model, host: host)
                .buttonStyle(AstraButtonStyle()).font(.astra(size: 14)).padding(24).astraPanel()
                .environment(\.accessibilityEnabled, true)
        }
        let view = HostedView(pane(model), width: 924, height: 400)
        defer { view.close() }
        func contentHeight() -> CGFloat {
            view.views(NSScrollView.self).first?.documentView?.frame.height ?? 0
        }
        try await view.wait(for: "local review") { contentHeight() > 200 }
        let collapsed = contentHeight()
        // Leave the argument rows mounted when the successful add clears the editor.
        let disclosure = "Review command and arguments"
        try await view.wait(for: "argument disclosure") {
            view.widgetElements().contains { $0.label == disclosure && $0.role == .disclosureTriangle }
        }
        let triangle = try #require(view.widgetElements().first { $0.label == disclosure && $0.role == .disclosureTriangle })
        try triangle.press()
        try await view.wait(for: "expanded argument rows") { contentHeight() > collapsed + 20 }
        try await view.clickButton("Add server")
        try await view.wait(for: "return to inventory after saving") {
            model.result == "Added local-proof." && view.views(NSTextField.self).contains { $0.isEditable }
        }
        #expect(model.draft.arguments.isEmpty)
        let saved = try extensionAction(await peer.calls[1])
        let request = try #require(saved["server"] as? [String: Any])
        #expect(request["args"] as? [String] == ["--verbose", "--verbose"])
        #expect(request["targets"] as? [String] == ["codex", "claude", "cursor"])
        let fresh = MCPSettingsModel()
        let reopened = HostedView(pane(fresh), width: 924, height: 400)
        defer { reopened.close() }
        try await reopened.wait(for: "saved local server") { fresh.inventory?.servers.first?.name == "local-proof" }
        #expect(await peer.kinds == ["mcp", "add_mcp", "mcp", "mcp"])
    }

    @Test func mcpRejectsStaleReviewAndUnmanagedRemoval() async throws {
        let peer = ExtensionSettingsPeer([.catalog(inventoryFixture), .catalog(inventoryFixture)])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        let server = try #require(model.inventory?.servers.first)
        model.show(.remove(server))
        await peer.advance()
        await host.refresh()
        await model.confirm(host: host)
        #expect(model.error?.contains("changed") == true && model.inventory == nil)
        await model.refresh(host: host)
        let unmanaged = try #require(model.inventory?.servers.last)
        model.show(.remove(unmanaged))
        await model.confirm(host: host)
        #expect(model.error != nil && model.target == nil)
        #expect(await peer.kinds == ["mcp", "mcp"])
    }

    @Test func mcpLostConfirmationRetainsDraftAndRefreshNeverReplays() async throws {
        let peer = ExtensionSettingsPeer([.catalog(emptyInventory), .lost, .catalog(inventoryFixture)])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        model.show(.add)
        model.draft = MCPDraft(name: "team-docs", address: "https://example.invalid/mcp")
        model.review()
        await model.confirm(host: host)
        #expect(model.error?.contains("unconfirmed") == true)
        #expect(model.result == nil && model.inventory == nil && model.draft.name == "team-docs")
        await host.refresh()
        await model.refresh(host: host)
        model.show(.add)
        model.review()
        #expect(model.error?.contains("already") == true)
        #expect(await peer.kinds == ["mcp", "add_mcp", "mcp"])
    }
}

extension ExtensionSettingsTests {
    @Test func mcpConfirmedWriteSurvivesRefreshFailureWithoutReplay() async throws {
        let peer = ExtensionSettingsPeer([.catalog(emptyInventory), .saved, .lost, .catalog(inventoryFixture)])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        model.show(.add)
        model.draft = MCPDraft(name: "team-docs", address: "https://example.invalid/mcp")
        model.review()
        await model.confirm(host: host)
        #expect(model.result == "Added team-docs.")
        #expect(model.error != nil && model.target == nil && model.draft.name.isEmpty)
        await host.refresh()
        await model.refresh(host: host)
        #expect(model.inventory?.servers.first?.name == "team-docs")
        #expect(await peer.kinds == ["mcp", "add_mcp", "mcp", "mcp"])
    }

    @Test func mcpCancellingAReviewClearsAllTransportFields() async throws {
        let peer = ExtensionSettingsPeer([.catalog(emptyInventory)])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        model.show(.add)
        model.draft = MCPDraft(name: "local", remote: false, command: "/private/test", arguments: [.init("--flag")], workspaceSettings: true)
        model.review()
        model.show(.list)
        await model.confirm(host: host)
        #expect(model.draft.command.isEmpty && model.draft.arguments.isEmpty && model.draft.name.isEmpty)
        #expect(await peer.kinds == ["mcp"])
    }
}

extension ExtensionSettingsTests {
    @Test func mcpActivationRequiresExplicitRevisionBoundReview() async throws {
        let off = inventoryFixture.replacingOccurrences(of: #""managed":true"#, with: #""managed":true,"codexEnabled":false"#)
        let enabled = off.replacingOccurrences(of: #""codexEnabled":false"#, with: #""codexEnabled":true"#)
            .replacingOccurrences(of: #""revision":"r1""#, with: #""revision":"r2""#)
        let review = #"{"revision":"r1.http","url":"https://example.invalid/mcp"}"#
        let peer = ExtensionSettingsPeer([.catalog(off), .catalog(review), .catalog(review), .saved,
                                           .catalog(enabled), .saved, .catalog(off)])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        let server = try #require(model.inventory?.servers.first)
        #expect(server.canChangeCodex)
        await model.reviewCodex(server, host: host)
        #expect(await peer.kinds == ["mcp", "review_mcp"])
        let preview = try extensionAction(await peer.calls[1])
        #expect(preview["revision"] as? String == "r1")
        model.show(.list)
        await model.confirm(host: host)
        #expect(await peer.kinds == ["mcp", "review_mcp"])
        await model.reviewCodex(server, host: host)
        await model.confirm(host: host)
        let activation = try extensionAction(await peer.calls[3])
        #expect(activation["enabled"] as? Bool == true)
        #expect(activation["revision"] as? String == "r1.http")
        let active = try #require(model.inventory?.servers.first)
        await model.reviewCodex(active, host: host)
        await model.confirm(host: host)
        let disabled = try extensionAction(await peer.calls[5])
        #expect(disabled["enabled"] as? Bool == false)
        #expect(disabled["revision"] as? String == "r2")
        #expect(await peer.kinds == ["mcp", "review_mcp", "review_mcp", "set_mcp_enabled", "mcp", "set_mcp_enabled", "mcp"])
    }

    @Test func mcpIncompleteLocalReviewCannotEnable() async throws {
        let off = inventoryFixture.replacingOccurrences(of: #""managed":true"#, with: #""managed":true,"codexEnabled":false"#)
            .replacingOccurrences(of: "http", with: "stdio")
        let peer = ExtensionSettingsPeer([.catalog(off), .catalog(#"{"revision":"other","command":"/private/example"}"#)])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        let server = try #require(model.inventory?.servers.first)
        await model.reviewCodex(server, host: host)
        #expect(model.error != nil)
        await model.confirm(host: host)
        #expect(await peer.kinds == ["mcp", "review_mcp"])
    }

    @Test func mcpConsentAndTroubleStayVisible() throws {
        var draft = MCPDraft(name: "docs", address: "https://example.invalid/mcp")
        #expect(try draft.request(existing: []).enableCodex == nil)
        draft.enableCodex = true
        #expect(try draft.request(existing: []).enableCodex == true)
        draft.targets = [.claude]
        #expect(try draft.request(existing: []).enableCodex == nil)
        let mixed = inventoryFixture.replacingOccurrences(of: #""codex","status":"configured""#,
                                                          with: #""codex","status":"failed""#)
        let inventory = try JSONDecoder().decode(MCPInventory.self, from: Data(mixed.utf8))
        #expect(inventory.rows.first?.summary == "Needs attention")
    }
}
