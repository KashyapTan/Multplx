import Foundation
import Testing
@testable import Multplx

private let inherited = """
{"id":"fixture-plugin","name":"report","kind":"mcp","origin":"plugin","plugin":"Accounting",
 "source":"Provider plugin","source_provider":"claude","managed":false,"transport":"unknown",
 "tools":["read_data"],"harnesses":[{"harness":"claude","status":"configured","detail":""}],
 "configuration":{"transport":"http","tls":true,"authentication":true,"headers":true,"tool_rules":true,
   "url":"https://private:private@private.invalid/private?key=private#private",
   "raw_headers":{"Authorization":"Bearer private"},"private":"private"}}
"""
private let managed = """
{"id":"fixture-managed","name":"report","kind":"mcp","origin":"settings","source":"Multplx",
 "managed":true,"transport":"stdio","revision":"private","codexEnabled":false,"tools":[],
 "harnesses":[{"harness":"codex","status":"configured","detail":""}],
 "configuration":{"transport":"stdio","arguments":2,"environment":true,"cwd":true,
   "command":"/private/bin","args":["--token","private"],"env":{"API_TOKEN":"private"}}}
"""

private func catalog(_ entries: [String], more: Bool = false) -> String {
    let next = more ? ",\"cursor\":\"next\"" : ""
    return "{\"servers\":[\(entries.joined(separator: ","))],\"warnings\":[]\(next)}"
}

@Test func mcpPreviewMasksInheritedAndEditableDefinitionsWithoutLoadingRawFields() throws {
    let inventory = try JSONDecoder().decode(MCPInventory.self, from: Data(catalog([inherited, managed]).utf8))
    let plugin = inventory.rows[0]
    let local = inventory.rows[1]
    #expect(plugin.originLabel.contains("Read-only") && plugin.originLabel.contains("Accounting"))
    #expect(!plugin.server.canEdit && !plugin.server.canChangeCodex)
    #expect(local.originLabel.contains("Editable") && local.server.canEdit)
    func configuration(_ row: MCPServerRow) throws -> [String: Any] {
        let json = row.configurationJSON
        for value in ["private", "Authorization", "--token", "Bearer", "API_TOKEN", "fixture-"] {
            #expect(!json.contains(value))
        }
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
        return try #require((object as? [String: [String: Any]])?["report"])
    }
    let http = try configuration(plugin)
    #expect(http["url"] as? String == "https://••••••••")
    for key in ["headers", "authentication", "tool_rules"] {
        #expect(http[key] as? String == "••••••••")
    }
    let command = try configuration(local)
    for key in ["command", "cwd", "env"] { #expect(command[key] as? String == "••••••••") }
    #expect(command["args"] as? [String] == ["••••••••"])
    #expect(command["argument_count"] as? Int == 2)
    #expect(command["codex_enabled"] as? Bool == false)
}

@Test func mcpPreviewNativeReportsNoInventedEndpointAndNoEditableGrant() throws {
    let native = """
    {"id":"native","name":"report","kind":"connector","origin":"application","source":"Provider application",
     "managed":false,"transport":"native","authenticated":true,"enabled":true,"tools":["list"],
     "harnesses":[{"harness":"codex","status":"available","detail":""}]}
    """
    let inventory = try JSONDecoder().decode(MCPInventory.self, from: Data(catalog([native]).utf8))
    let row = try #require(inventory.rows.first)
    #expect(row.originLabel.contains("Read-only") && !row.server.canEdit)
    let json = row.configurationJSON
    #expect(json.contains("connector") && json.contains("authenticated"))
    #expect(!json.contains("url") && !json.contains("command") && !json.contains("headers"))
}

extension ExtensionSettingsTests {
    @Test func mcpOverlappingPagesPreserveDistinctSourcesAndRejectConflictingEvidence() async throws {
        let first = catalog([inherited], more: true)
        let conflict = inherited.replacingOccurrences(of: "configured", with: "disabled")
        let peer = ExtensionSettingsPeer([.catalog(first), .catalog(catalog([inherited, managed])),
                                          .catalog(first), .catalog(catalog([conflict]))])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        #expect(model.visibleRows.map(\.id) == ["fixture-plugin", "fixture-managed"])
        model.search = "read_data"
        model.filters = MCPFilters(provider: "claude", origin: "Plugin", status: "Configured")
        model.expandedID = "fixture-plugin"
        await model.refresh(host: host)
        #expect(model.error != nil && !model.editable(host))
        #expect(model.visibleRows.map(\.id) == ["fixture-plugin"])
        #expect(model.search == "read_data" && model.filters.count == 3 && model.expandedID == "fixture-plugin")
        #expect(await peer.kinds == ["mcp", "mcp_page", "mcp", "mcp_page"])
    }

    @Test func mcpBackgroundDiscoveryKeepsFiltersSelectionAndDraftThroughClose() async throws {
        let peer = ExtensionSettingsPeer([.catalog(catalog([inherited])), .catalog(catalog([managed, inherited]))])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.synchronize(host: host)
        model.search = "report"
        model.filters = MCPFilters(provider: "claude", origin: "Plugin")
        model.expandedID = "fixture-plugin"
        host.toolDiscovery.didChange()
        await model.synchronize(host: host)
        #expect(model.expandedID == "fixture-plugin" && model.expanded == 1)
        #expect(model.visibleRows.map(\.id) == ["fixture-plugin"])
        model.expandedID = nil
        model.show(.add)
        model.draft = MCPDraft(name: "another", address: "https://fixture.invalid/mcp")
        model.review()
        guard case .confirmAdd = model.screen else { Issue.record("No confirmation"); return }
        model.close()
        guard case .add = model.screen else { Issue.record("Confirmation remained armed"); return }
        #expect(model.draft.name == "another" && model.filters.count == 2 && model.search == "report")
        model.revealList()
        #expect(model.browsing && model.suspendedDraft?.name == "another")
        #expect(model.visibleRows.map(\.id) == ["fixture-plugin"])
        model.show(.add)
        #expect(model.draft.address == "https://fixture.invalid/mcp" && model.suspendedDraft == nil)
        await model.confirm(host: host)
        #expect(await peer.kinds == ["mcp", "mcp"])
    }
}

@Test func mcpControlIDsSeparateSameNameSourcesWithoutExposingHandles() async throws {
    let unique = managed.replacingOccurrences(of: "report", with: "archive")
        .replacingOccurrences(of: "fixture-managed", with: "fixture-other")
    let input = try JSONDecoder().decode(MCPInventory.self, from: Data(catalog([inherited, managed, unique]).utf8))
    let index = await MCPIndex.build(input, projects: [])
    let rows = index.rows
    #expect(Set(rows.map(\.controlID)).count == 3)
    #expect(rows.last?.controlID == "archive")
    #expect(rows.allSatisfy { !$0.controlID.contains("private") && !$0.controlID.contains("fixture-") })
    let filtered = rows.filter { $0.matches("read_data") }
    #expect(filtered.count == 1 && filtered[0].controlID == rows[0].controlID)
    let refreshed = inherited.replacingOccurrences(of: "configured", with: "connected")
    let reordered = try JSONDecoder().decode(MCPInventory.self, from: Data(catalog([unique, managed, refreshed]).utf8))
    #expect(reordered.rows.map(\.controlID) == rows.reversed().map(\.controlID))
}
