import Foundation
import Testing
@testable import Multplx

@Suite(.serialized)
struct MCPLiveTests {
    @Test func cachedToolsAreNotALiveConnection() throws {
        let row: ChatObject = [
            "name": "docs", "runtimeStatus": NSNull(), "httpOrigin": "https://fixture-secret",
            "serverCapabilities": ["tools": [:]], "toolsError": "fixture-secret", "tools": [
                "one": ["name": "query", "description": "fixture-secret"], "two": ["name": "/private/key"],
                "three": ["name": "sk-fixture-secret"], "four": ["name": "foo bar"], "five": ["name": "read"]
            ]
        ]
        let server = try #require(MCPLiveServer.codex(row))
        #expect(server.status == "unknown")
        #expect(server.tools == ["query", "read"])
        #expect(!String(describing: server).contains("fixture-secret"))
        #expect(MCPLiveServer.codex(["name": "https://private:password"]) == nil)
        #expect(MCPLiveServer.codex(["name": "docs", "serverCapabilities": ["tools": [:]]])?.status == "connected")
        #expect(MCPLiveServer.codex(["name": "docs", "runtimeStatus": "disabled"])?.status == "disabled")
        #expect(MCPLiveServer.codex(["name": "docs", "status": "failed", "error": "fixture-secret",
                                     "failureReason": "reauthenticationRequired"], startup: true)?.status == "auth_required")
        #expect(!MCPLiveSnapshot.supportsThreadScope("0.123.0"))
        #expect(!MCPLiveSnapshot.supportsThreadScope(nil))
        #expect(MCPLiveSnapshot.supportsThreadScope("0.174.0"))
    }

    @Test @MainActor func repeatedCursorRejectsPartialCatalog() async {
        await #expect(throws: ChatFailure.self) {
            _ = try await MCPLiveSnapshot.codex(thread: "fixture") { _ in
                ["data": [["name": "docs"]], "nextCursor": "next"]
            }
        }
    }

    @Test @MainActor func reloadAndListOnTheVerifiedThreadWithoutInterruptingIt() async throws {
        let fixture = try ChatProviderFixture()
        try await fixture.bind(webSocket: false, managed: true)
        try fixture.mark("pending-managed-startup-approval")
        let chat = ChatController(environment: fixture.environment)
        defer { chat.configure(home: nil) }
        chat.configure(home: fixture.home)
        try #require(await chatEventually { chat.canReloadMCP && chat.isWorking })
        await chat.refreshMCP(home: fixture.home, reload: true)
        #expect(chat.liveMCP.servers.map(\.name) == ["docs", "private"])
        #expect(chat.liveMCP.servers.map(\.status) == ["connected", "auth_required"])
        #expect(chat.liveMCP.servers.first?.tools == ["query"])
        #expect(fixture.calls("config/mcpServer/reload").count == 1)
        #expect(fixture.calls("mcpServerStatus/list").count == 2)
        #expect(fixture.calls("turn/start").isEmpty && fixture.calls("turn/interrupt").isEmpty)
        #expect(fixture.calls("reply").isEmpty)
        #expect(chat.isWorking && chat.pendingPrompts.count == 1)
        try fixture.mark("reject-mcp")
        await chat.refreshMCP(home: fixture.home, reload: true)
        #expect(chat.liveMCP.detail.contains("Reload unconfirmed"))
        #expect(!chat.liveMCP.detail.contains("fixture-secret"))
        try fixture.writeOwnerLock(valid: false)
        await chat.refreshMCP(home: fixture.home, reload: true)
        #expect(fixture.calls("config/mcpServer/reload").count == 2)
        #expect(chat.liveMCP.servers.isEmpty)
    }

    @Test @MainActor func eventRefreshesOnlyTheConnectedThreadAndClearsOnDisconnect() async throws {
        let fixture = try ChatProviderFixture()
        try await fixture.bind(webSocket: true)
        try fixture.mark("mcp-event")
        let chat = ChatController(environment: fixture.environment)
        defer { chat.configure(home: nil) }
        chat.configure(home: fixture.home)
        try #require(await chatEventually { chat.canReloadMCP })
        await chat.refreshMCP(home: fixture.root, reload: true)
        #expect(fixture.calls("config/mcpServer/reload").isEmpty)
        await chat.refreshMCP(home: fixture.home)
        try #require(await chatEventually { fixture.calls("mcpServerStatus/list").count == 4 })
        #expect(chat.liveMCP.servers.map(\.name) == ["docs", "private"])
        #expect(fixture.calls("config/mcpServer/reload").isEmpty)
        chat.configure(home: nil)
        #expect(chat.liveMCP.servers.isEmpty)
        #expect(!chat.canReloadMCP)
    }
}
