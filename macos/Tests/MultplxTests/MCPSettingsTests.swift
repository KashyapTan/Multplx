import SwiftUI
import Testing
@testable import Multplx

private let inventoryFixture = """
{"servers":[
 {"name":"team-docs","transport":"http","source":"Multplx","managed":true,"revision":"r1","tools":[],"harnesses":[
  {"harness":"codex","status":"configured","detail":""},
  {"harness":"claude","status":"configured","detail":"Restart existing sessions to apply changes."},
  {"harness":"cursor","status":"configured","detail":"Restart existing sessions to apply changes."},
  {"harness":"pi","status":"configured","detail":"Reload or restart Pi to apply changes."}]},
 {"name":"local-search","transport":"stdio","source":"Claude","managed":false,"tools":[],"harnesses":[
  {"harness":"claude","status":"configured","detail":""}]}
],"warnings":[]}
"""

private let liveFixture = MCPLiveSnapshot(servers: [
    .init(harness: .codex, name: "team-docs", status: "connected", detail: "",
          tools: ["search_pages", "get_page", "list_collections"]),
    .init(harness: .codex, name: "design", status: "auth_required", detail: "Sign in with Codex.", tools: [])
], detail: "Live status reflects the main Codex conversation.")

@Test func mcpSettingsMatchOnlyProviderSpecificConnections() throws {
    let inventory = try JSONDecoder().decode(MCPInventory.self, from: Data(inventoryFixture.utf8))
    var live = liveFixture
    live.servers.append(.init(harness: .codex, name: "local-search", status: "connected", detail: "", tools: []))
    let rows = inventory.rows(live: live)
    try #require(rows.count == 4)
    #expect(rows[0].summary == "Connected · Codex")
    #expect(rows[0].matches("PAGE"))
    #expect(rows[0].tools == ["get_page", "list_collections", "search_pages"])
    #expect(rows[1].summary == "Configured")
    #expect(rows[2].summary == "Sign-in required")
    #expect(rows[3].server == nil)
    live.matchesProfile = false
    #expect(inventory.rows(live: live).allSatisfy { $0.server == nil || $0.live.isEmpty })
    let pi = MCPLiveServer(harness: .pi, name: "design", status: "unknown", detail: "", tools: ["search"])
    #expect(MCPServerRow(server: nil, live: [pi]).summary == "Registered · Pi")
    let ambiguous = MCPInventory(servers: inventory.servers + inventory.servers, warnings: [])
    #expect(ambiguous.rows(live: liveFixture).allSatisfy { $0.server == nil || $0.live.isEmpty })
}

@Test func mcpSettingsValidateAndSeparateTransportInputs() throws {
    func payload(_ value: MCPDraft) throws -> [String: Any] {
        let decoded = try JSONSerialization.jsonObject(with: value.request(existing: []))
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
    #expect(http["targets"] as? [String] == ["codex", "claude", "cursor", "pi"])
    draft.remote = false
    draft.targets = [.pi]
    let local = try payload(draft)
    #expect(local["url"] == nil)
    #expect(local["command"] as? String == draft.command)
    #expect(local["args"] as? [String] == draft.arguments.map(\.value))
    #expect(local["targets"] as? [String] == ["pi"])
    draft.targets = []
    #expect(throws: WorkspaceFailure.self) { try draft.request(existing: []) }
    draft.targets = [.codex]
    for command in ["", "abc --arg", "${HOME}/bin", "tool\n"] {
        draft.command = command
        #expect(throws: WorkspaceFailure.self) { try draft.request(existing: []) }
    }
    draft.command = "tool"
    for name in ["", "bad name", "Multplx-status", "/a", String(repeating: "x", count: 65)] {
        draft.name = name
        #expect(throws: WorkspaceFailure.self) { try draft.request(existing: []) }
    }
}

@MainActor extension NativeSessionTests {
    private func captureMCP(_ name: String, _ host: NSView) async throws {
        guard let path = ProcessInfo.processInfo.environment["MX_MCP_SCREENSHOTS"] else { return }
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let data = try #require(image.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
    }

    @Test func mcpSettingsClickReviewAndApplyInDisposableHome() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let mx = root.appendingPathComponent("mx")
        let script = """
        #!/bin/sh
        [ "$1" = mcp ] && [ "$3" = --json ] && [ "$#" = 3 ] && [ "$HOME" = "$MX_HOME" ] || exit 2
        if [ -f "$HOME/failure" ]; then echo '/secret/path' >&2; exit 1; fi
        if [ "$2" != list ]; then /bin/cat > "$HOME/$2"; fi
        if [ "$2" = add ]; then
            echo '\(inventoryFixture.replacingOccurrences(of: "team-docs", with: "calendar"))'
        else
            echo '\(inventoryFixture)'
        fi
        """
        try script.write(to: mx, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mx.path)
        let environment = ["HOME": root.path, "MX_MACOS_EXECUTABLE": mx.path]
        let model = MCPSettingsModel(environment: environment)
        var reloads = [Bool]()
        var pendingPi: [String: String]?
        func pane(_ model: MCPSettingsModel) -> some View {
            MCPSettingsPane(model: model, home: root, live: liveFixture, canReload: true, canReloadPi: false) {
                reloads.append($0.reloadCodex)
                pendingPi = $0.piAdd
            }
                .buttonStyle(AstraButtonStyle()).font(.system(size: 14)).padding(24).astraPanel()
        }
        let view = HostedView(pane(model), width: 924, height: 768)
        defer { view.close() }
        view.window.appearance = NSAppearance(named: .aqua)
        try await view.wait(for: "MCP list") { model.inventory != nil || model.error != nil }
        try #require(model.error == nil)
        #expect(reloads == [false])
        try await view.wait(for: "search field") { view.views(NSTextField.self).contains { $0.isEditable } }
        try await captureMCP("light", view.host)
        try view.click(CGPoint(x: 90, y: 188))
        try await view.wait(for: "expanded tools") { model.expanded == 0 }
        view.window.appearance = NSAppearance(named: .darkAqua)
        try await captureMCP("dark", view.host)
        try view.click(CGPoint(x: 846, y: 40))
        try await view.wait(for: "MCP form") {
            if case .add = model.screen { return true }
            return false
        }
        model.draft = MCPDraft(name: "calendar", address: "https://example.invalid/mcp")
        try await view.wait(for: "server name") { view.views(NSTextField.self).contains { $0.stringValue == "calendar" } }
        try await captureMCP("add", view.host)
        let submit = CGPoint(x: 862, y: 728)
        try view.click(submit)
        try await view.wait(for: "MCP review") {
            if case .confirmAdd = model.screen { return true }
            return false
        }
        try await captureMCP("review", view.host)
        let add = root.appendingPathComponent("add")
        #expect(!files.fileExists(atPath: add.path))
        try await Task.sleep(for: .milliseconds(60))
        try view.click(submit)
        try await view.wait(for: "add and live reload") { reloads == [false, true] }
        let dataSent = try JSONSerialization.jsonObject(with: Data(contentsOf: add))
        let request = try #require(dataSent as? [String: Any])
        #expect(pendingPi == ["name": "calendar", "revision": "r1"])
        #expect(request["name"] as? String == "calendar")
        let server = try #require(model.inventory?.servers.first)
        model.show(.remove(server))
        await model.submit(home: root.appendingPathComponent("other"), live: liveFixture) { _ in Issue.record("Reloaded the wrong workspace") }
        #expect(model.error?.contains("changed") == true)
        await model.submit(home: root, live: liveFixture) { change in
            #expect(change.piRemove == pendingPi)
            reloads.append(change.reloadCodex)
        }
        let data = try Data(contentsOf: root.appendingPathComponent("remove"))
        let removed = try JSONDecoder().decode([String: String].self, from: data)
        #expect(removed == ["name": "calendar", "revision": "r1"])
        #expect(reloads.last == true)

        let small = MCPSettingsModel(environment: environment)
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
        try Data().write(to: root.appendingPathComponent("failure"))
        model.show(.list)
        await model.submit(home: root, live: liveFixture) { _ in }
        #expect(model.error != nil && model.inventory == nil)
        #expect(model.error?.contains("/secret") == false)
    }
}

@MainActor extension NativeSessionTests {
    @Test func mcpSettingsExpandedLocalReviewSavesOnceAndReopens() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let mx = root.appendingPathComponent("mx")
        let inventory = inventoryFixture.replacingOccurrences(of: "team-docs", with: "local-proof")
            .replacingOccurrences(of: "http", with: "stdio")
        let script = """
        #!/bin/sh
        echo "$2" >> "$HOME/calls"
        if [ "$2" = add ]; then /bin/cat > "$HOME/request"; fi
        if [ -f "$HOME/request" ]; then echo '\(inventory)'; else echo '{"servers":[],"warnings":[]}'; fi
        """
        try script.write(to: mx, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mx.path)
        let environment = ["HOME": root.path, "MX_MACOS_EXECUTABLE": mx.path]
        let model = MCPSettingsModel(environment: environment)
        await model.submit(home: root, live: .init()) { _ in }
        model.show(.add)
        model.draft = MCPDraft(name: "local-proof", remote: false, command: "/usr/bin/false",
                               arguments: [.init("--verbose")])
        await model.submit(home: root, live: .init()) { _ in Issue.record("Review performed a write") }
        func pane(_ model: MCPSettingsModel) -> some View {
            MCPSettingsPane(model: model, home: root, live: .init(), canReload: false, canReloadPi: false) { _ in }
                .buttonStyle(AstraButtonStyle()).font(.system(size: 14)).padding(24).astraPanel()
        }
        let view = HostedView(pane(model), width: 924, height: 400)
        defer { view.close() }
        func contentHeight() -> CGFloat {
            view.views(NSScrollView.self).first?.documentView?.frame.height ?? 0
        }
        try await view.wait(for: "local review") { contentHeight() > 200 }
        let collapsed = contentHeight()
        // Leave the argument rows mounted when the successful add clears the editor.
        try view.click(CGPoint(x: 29, y: 163))
        try await view.wait(for: "expanded argument rows") { contentHeight() > collapsed + 20 }
        try view.click(CGPoint(x: 860, y: 360))
        try await view.wait(for: "return to inventory after saving") {
            model.result == "Added local-proof." && view.views(NSTextField.self).contains { $0.isEditable }
        }
        #expect(model.draft.arguments.isEmpty)
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("request")))
        let request = try #require(saved as? [String: Any])
        #expect(request["args"] as? [String] == ["--verbose"])
        #expect(request["targets"] as? [String] == ["codex", "claude", "cursor", "pi"])
        let fresh = MCPSettingsModel(environment: environment)
        let reopened = HostedView(pane(fresh), width: 924, height: 400)
        defer { reopened.close() }
        try await reopened.wait(for: "saved local server") { fresh.inventory?.servers.first?.name == "local-proof" }
        let calls = try String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8)
        #expect(calls == "list\nadd\nlist\n")
    }
}
