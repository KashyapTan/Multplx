import SwiftUI
import Testing
@testable import Multplx

private let connector = """
{"id":"provider-app","name":"Ledger","source":"Codex","kind":"app","origin":"application",
 "managed":false,"transport":"native","tools":["read_total"],"tool_count":1,"authenticated":true,
 "harnesses":[{"harness":"codex","status":"available","detail":""}],
 "effective":{"available":["main"],"restricted":["child"]},"observed_at":1700000000000,
 "library_id":"app-ledger","excludable":true}
"""
private let local = """
{"id":"local-service","name":"Ledger","source":"Tool library","kind":"mcp","origin":"local",
 "managed":false,"transport":"stdio","tools":[],"project_id":"books","library_id":"lib-ledger",
 "providers":["claude"],"roles":["reviewer"],"conversation_id":"child",
 "harnesses":[{"harness":"claude","status":"assigned","detail":""}]}
"""

private func inventoryPage(_ rows: [String], cursor: String? = nil, observed: UInt64? = nil) -> String {
    let next = cursor.map { ",\"cursor\":\"\($0)\"" } ?? ""
    let stamp = observed.map { ",\"native_observed_at\":{\"codex\":\($0)}" } ?? ""
    return "{\"servers\":[\(rows.joined(separator: ","))],\"warnings\":[]\(next)\(stamp)}"
}

@Test func mcpIntegrationScopeSearchAndAccurateStatus() async throws {
    let org = connector.replacingOccurrences(of: "provider-app", with: "org")
        .replacingOccurrences(of: "application", with: "organization")
        .replacingOccurrences(of: "available", with: "connected")
        .replacingOccurrences(of: "\"app\"", with: "\"mcp\"")
        .replacingOccurrences(of: "\"excludable\":true", with: "\"excludable\":false")
    let value = try JSONDecoder().decode(MCPInventory.self, from: Data(inventoryPage([connector, local, org]).utf8))
    let index = await MCPIndex.build(value, projects: [.init(id: "books", name: "Accounts", path: "/private/hidden")])
    #expect(index.rows.map(\.id) == ["provider-app", "local-service", "org"])
    #expect(index.rows.map(\.summary) == ["Available natively", "Assigned", "Connected"])
    #expect(index.counts == "3 integrations · 1 connected · 1 available natively")
    let app = index.rows[0]
    #expect(app.matches("connector") && app.matches("codex") && app.matches("total"))
    #expect(app.server.authenticated == true && app.server.effective?["restricted"] == ["child"])
    #expect(app.libraryAction == "Manage access…")
    #expect(index.rows[1].matches("reviewer") && index.rows[1].matches("accounts"))
    #expect(index.rows[1].libraryAction == "Manage in Tool library…")
    #expect(index.rows[2].matches("organization") && index.rows[2].libraryAction == "View in Tool library…")
    #expect(index.rows.allSatisfy { !$0.matches("hidden") && !$0.server.canChangeCodex })
}

@Test func mcpLargeCatalogFiltersPrivateNamesAndSearchesAcrossTheFullList() throws {
    let names = (1...1200).map { "\"tool_\($0)\"" } + ["\"sk-secret\"", "\"/private/path\""]
    let json = inventoryPage([connector.replacingOccurrences(of: "\"read_total\"", with: names.joined(separator: ","))])
    let value = try JSONDecoder().decode(MCPInventory.self, from: Data(json.utf8))
    let row = try #require(value.rows.first)
    #expect(row.tools.count == 1200 && row.matches("TOOL_1200"))
    #expect(!row.matches("private") && !row.matches("secret"))
    for (state, label) in ["previously_used": "Previously used", "unknown": "Unknown", "disabled": "Disabled",
                           "auth_required": "Sign-in required", "assigned": "Assigned", "excluded": "Excluded",
                           "discovering": "Discovering", "failed": "Unavailable", "configured": "Configured"] {
        #expect(MCPServerRow.status(state) == label)
    }
}

extension ExtensionSettingsTests {
    @Test func mcpReadsEveryPageAndRejectsRepeatedCursorWithoutReplacingVisibleRows() async throws {
        let page = inventoryPage([connector], cursor: "next")
        let peer = ExtensionSettingsPeer([.catalog(page), .catalog(inventoryPage([local])), .catalog(page), .catalog(page)])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.synchronize(host: host)
        #expect(model.index?.rows.count == 2)
        let action = try extensionAction(await peer.calls[1])
        #expect(action["cursor"] as? String == "next")
        model.expandedID = "local-service"
        model.search = "Ledger"
        await model.refresh(host: host)
        #expect(model.error != nil && !model.editable(host))
        #expect(model.index?.rows.count == 2 && model.expandedID == "local-service" && model.search == "Ledger")
        #expect(await peer.kinds == ["mcp", "mcp_page", "mcp", "mcp_page"])
    }

    @Test func mcpPaneTracksApplicationAndNativeChangesWithoutChangingUserSelection() async throws {
        let peer = ExtensionSettingsPeer([.catalog(inventoryPage([local])), .catalog(inventoryPage([connector, local])),
                                          .catalog(inventoryPage([connector]))])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        let view = HostedView(MCPSettingsPane(model: model, host: host), width: 630, height: 450)
        defer { view.close() }
        try await view.wait(for: "first inventory") { model.inventory?.servers.count == 1 }
        model.expandedID = "local-service"
        model.search = "ledger"
        await peer.inventoryChanged(application: 1)
        await host.refresh()
        try await view.wait(for: "application change") { model.index?.rows.count == 2 }
        #expect(model.expanded == 1 && model.search == "ledger")
        await peer.inventoryChanged(native: 1)
        await host.refresh()
        try await view.wait(for: "native update") { model.expandedID == nil }
        #expect(model.index?.rows.map(\.id) == ["provider-app"])
        #expect(model.search == "ledger")
        #expect(await peer.kinds == ["mcp", "mcp", "mcp"])
    }

    @Test func mcpRejectsPreviousAccountConfirmationAndDiscardsPrivateRows() async throws {
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        let peer = ExtensionSettingsPeer([.catalog(inventoryPage([connector], observed: now)), .lost],
                                         discoveryAccount: "first")
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.synchronize(host: host)
        let inventory = try #require(model.inventory)
        #expect(!inventory.needsDiscovery("codex", now: now + 299_999))
        #expect(inventory.needsDiscovery("codex", now: now + 300_000))
        #expect(inventory.needsDiscovery("claude", now: now))
        model.show(.add)
        model.draft = MCPDraft(name: "books", address: "https://example.invalid/mcp")
        model.review()
        await peer.switchAccount("second")
        await host.refresh()
        await model.synchronize(host: host)
        #expect(model.index == nil && !model.editable(host))
        #expect(model.draft.name == "books" && model.error != nil)
        #expect(await peer.kinds == ["mcp", "mcp"])
    }
}

extension ExtensionSettingsTests {
    @Test func mcpDiscoveryKeepsLocalRowsAndDoesNotRestartAfterCompletion() async throws {
        let began = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        defer { resume.continuation.finish() }
        let peer = ExtensionSettingsPeer([.catalog(inventoryPage([local])),
                                          .heldDiscovery(began.continuation, resume.stream),
                                          .catalog(inventoryPage([local, connector]))], discoveryAccount: "fixture")
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.synchronize(host: host)
        for await _ in began.stream { break }
        #expect(model.index?.rows.map(\.id) == ["local-service"])
        #expect(model.trackingProgress && model.discoveryStatus.contains("Codex"))
        #expect(model.editable(host))
        model.expandedID = "local-service"
        model.search = "reviewer"
        resume.continuation.finish()
        try await waitForSettings { model.inventory?.servers.count == 2 }
        #expect(!model.trackingProgress && model.expandedID == "local-service")
        #expect(model.search == "reviewer")
        #expect(await peer.kinds == ["mcp", "discovery", "mcp"])
    }

    @Test func mcpLibraryLinkUsesStableIDAndProjectAndDoesNotOfferWorkspaceMutation() async throws {
        let value = try JSONDecoder().decode(MCPInventory.self, from: Data(inventoryPage([local]).utf8))
        let row = try #require(value.rows.first)
        var item, project: String?
        let card = MCPServerCard(row: row, expanded: true, busy: false, toggle: {},
                                 changeCodex: { _ in Issue.record("Unexpected activation") },
                                 remove: { _ in Issue.record("Unexpected removal") },
                                 openLibrary: { item = $0; project = $1 })
        let view = HostedView(card.environment(\.accessibilityEnabled, true).astraPanel(), width: 420, height: 460)
        defer { view.close() }
        let label = try #require(row.libraryAction)
        try await view.wait(for: "local management") { view.widgetElements().contains { $0.label == label } }
        #expect(!view.widgetElements().contains { $0.label == "Remove Ledger" })
        try await view.pressWidget(label)
        try await view.wait(for: "library navigation") { item == "lib-ledger" && project == "books" }
        try await view.pressWidget("Access & source")
        try await view.wait(for: "role assignments") {
            view.widgetElements().contains { ($0.label + $0.value).contains("Reviewer") }
        }
    }
}

@Test func mcpSameNameFileAndCLIKeepDistinctSourcesActionsAndSearchResults() async throws {
    let configuration = """
    {"id":"profile","name":"Reports","kind":"mcp","origin":"provider","source":"Provider configuration",
     "source_provider":"codex","managed":false,"transport":"unknown","tools":[],"harnesses":[]}
    """
    let cli = """
    {"id":"installed","name":"Reports","kind":"mcp","origin":"provider","source":"Provider CLI",
     "source_provider":"codex","managed":false,"transport":"native","library_id":"installed","tools":["list"],
     "harnesses":[{"harness":"codex","status":"available","detail":""}]}
    """
    let value = try JSONDecoder().decode(MCPInventory.self, from: Data(inventoryPage([configuration, cli]).utf8))
    let index = await MCPIndex.build(value, projects: [])
    #expect(index.counts == "2 entries · 1 available natively")
    try #require(index.rows.map(\.id) == ["profile", "installed"])
    let file = index.rows[0], native = index.rows[1]
    #expect(file.source.hasPrefix("Config file · ") && native.source.hasPrefix("CLI · "))
    #expect(file.matches("Codex") && native.matches("Codex"))
    #expect(file.matches("file") && !native.matches("file"))
    #expect(!file.matches("CLI") && native.matches("CLI"))
    #expect(!file.matches("list") && native.matches("list"))
    #expect(file.libraryAction == nil && file.server.discoveryProvider == nil)
    #expect(native.libraryAction != nil && native.server.discoveryProvider == "codex")
    #expect(index.providerFiles["codex"]?.map(\.id) == ["profile"])
    #expect(index.rows.allSatisfy { !$0.server.canEdit })
}

@Test func mcpSamePluginOrProjectSourceTextDistinguishesFileAndCLI() async throws {
    for (origin, source) in [("plugin", "Provider plugin"), ("project", "Project configuration")] {
        func record(_ id: String, _ transport: String) -> String {
            """
            {"id":"\(id)","name":"Shared","kind":"mcp","origin":"\(origin)","source":"\(source)",
             "source_provider":"codex","managed":false,"transport":"\(transport)","tools":[],"harnesses":[],
             "project_id":"books","plugin":"Ledger"}
            """
        }
        let data = inventoryPage([record("preview", "native"), record("config", "unknown")])
        let value = try JSONDecoder().decode(MCPInventory.self, from: Data(data.utf8))
        let index = await MCPIndex.build(value, projects: [.init(id: "books", name: "Accounts", path: "/private/hidden")])
        try #require(index.rows.map(\.id) == ["preview", "config"])
        let labels = index.rows.map(\.source)
        #expect(labels[0].hasPrefix("CLI · ") && labels[1].hasPrefix("Config file · "))
        #expect(labels.allSatisfy { $0.contains("Ledger") && $0.contains("Accounts") && !$0.contains("hidden") })
        #expect(index.providerFiles["codex"]?.map(\.id) == ["config"])
        #expect(index.rows.allSatisfy { !$0.server.canEdit && $0.libraryAction == nil })
    }
}

private let savedRule = """
{"id":"integration","library_id":"integration","kind":"mcp","name":"Books","origin":"provider",
 "transport":"native","source":"Provider CLI","source_provider":"codex","providers":["codex"],
 "managed":false,"saved_only":true,"excludable":true,"project_id":"books","tools":[],"effective":{},
 "assignments":[{"project_id":"books","roles":["reviewer"],"enabled":false,"excluded":true,"suspended":true}],
 "harnesses":[{"harness":"codex","status":"unknown","detail":"Access rules are saved."}]}
"""

@Test func mcpSavedRulePreservesExclusionAndReviewScopeWithoutLiveClaims() async throws {
    let value = try JSONDecoder().decode(MCPInventory.self, from: Data(inventoryPage([savedRule]).utf8))
    let index = await MCPIndex.build(value, projects: [.init(id: "books", name: "Accounting", path: "/private/hidden")])
    let row = try #require(index.rows.first)
    #expect(row.source == "Saved rule · MCP · Codex · Accounting")
    #expect(row.summary == "Excluded · Review")
    #expect(row.matches("excluded") && row.matches("Accounting") && !row.matches("hidden"))
    #expect(row.assignments.first?.label == "Accounting · Excluded · Review · Reviewer")
    #expect(row.assignments.first?.id == "books" && row.server.projectID == "books")
    #expect(row.libraryAction == "Review access…" && row.server.libraryID == row.id)
    #expect(row.server.discoveryProvider == "codex" && !row.server.canEdit)
    #expect(row.server.authenticated == nil && row.server.liveChats == nil && row.server.effective?.isEmpty == true)
    #expect(index.providerFiles.isEmpty && index.counts == "1 integration · 1 needs attention")
}

extension ExtensionSettingsTests {
    @Test func mcpSavedAssignmentAwaitsVerificationAndUsesOnlySettingsInventory() async throws {
        let saved = savedRule.replacingOccurrences(
            of: #""enabled":false,"excluded":true,"suspended":true"#,
            with: #""enabled":true,"excluded":false,"suspended":false"#)
        let verified = saved.replacingOccurrences(of: #""saved_only":true"#, with: #""observed_at":10"#)
            .replacingOccurrences(of: #""status":"unknown""#, with: #""status":"available""#)
            .replacingOccurrences(of: #""tools":[]"#, with: #""tools":["read_books"]"#)
        let peer = ExtensionSettingsPeer([.catalog(inventoryPage([saved])),
                                          .catalog(inventoryPage([verified, connector])),
                                          .catalog(inventoryPage([saved]))])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.synchronize(host: host)
        let initial = try #require(model.index?.rows.first)
        #expect(initial.summary == "Needs verification" && initial.matches("Saved assignment"))
        #expect(!initial.matches("Assigned") && !initial.matches("read_books"))
        model.expandedID = initial.id

        await peer.inventoryChanged(native: 1)
        await host.refresh()
        await model.synchronize(host: host)
        let current = try #require(model.index?.rows.first)
        #expect(current.id == initial.id && current.source == "CLI · MCP · Codex · Project")
        #expect(current.summary == "Available natively" && current.matches("read_books"))
        #expect(model.index?.rows.count == 2)

        // A subsequent host result can retain the rule without returning the
        // app or tools. Never rehydrate them from another surface's directory.
        await peer.inventoryChanged(native: 2)
        await host.refresh()
        await model.synchronize(host: host)
        let last = try #require(model.index?.rows.first)
        #expect(model.expandedID == initial.id && model.index?.rows.count == 1)
        #expect(last.source == initial.source && last.summary == initial.summary && last.tools.isEmpty)
        #expect(await peer.kinds == ["mcp", "mcp", "mcp"])
    }
}
