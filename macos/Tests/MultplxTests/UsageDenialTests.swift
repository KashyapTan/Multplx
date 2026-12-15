import Foundation
import Testing
@testable import Multplx

private actor AllowancePeer: NativeHostTransport {
    var agent: NativeAgent
    var account = "private-binding"
    var allowed = false
    private(set) var writes: [String] = []
    private(set) var resumeAccount: String?

    init(_ agent: NativeAgent) { self.agent = agent }
    func switchAccount() { account = "replacement" }
    func permit() { allowed = true }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let body = try #require(try JSONSerialization.jsonObject(with: request) as? [String: Any])
        let op = try #require(body["op"] as? String)
        if op == "hello" || op == "snapshot" {
            let other = ChatFixture.agent("other", provider: "claude")
            let state = ChatFixture.projection([agent, other])
            var snapshot = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
            let usage: [String: Any] = ["observed_at_ms": UInt64(Date.now.timeIntervalSince1970 * 1_000), "allowed": allowed]
            let codex: [String: Any] = ["id": "codex", "state": "connected", "models": ["base"], "version": "1",
                                         "account": account, "account_display": "ChatGPT · Personal · plus", "usage": usage]
            let otherInfo: [String: Any] = [
                "id": "claude", "state": "connected", "models": ["other"], "version": "2.1.332",
                "account": "other", "auth_source": "cli", "supports_cli_login": true, "roles": ["researcher"]
            ]
            snapshot["providers"] = [codex, otherInfo]
            return try JSONSerialization.data(withJSONObject: ["v": 1, "id": id, "type": "snapshot", "snapshot": snapshot])
        }
        writes.append(op)
        if op == "refresh_usage" {
            try #require(body["account"] as? String == account)
            allowed = true
        }
        if op == "resume" { resumeAccount = body["account"] as? String }
        if op == "add_attachment" { switchAccount() }
        return try JSONSerialization.data(withJSONObject: ["v": 1, "id": id, "type": "receipt", "cursor": 2,
            "status": "saved", "message": "Saved", "attachment_id": "opaque"])
    }
}

@MainActor struct UsageDenialTests {
    private func start(_ agent: NativeAgent) async -> (NativeHostStore, ChatController, AllowancePeer) {
        let peer = AllowancePeer(agent)
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "/Workspace")
        let host = NativeHostStore(home: home, transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        return (host, controller, peer)
    }

    @Test func staleUnknownAndResetReadingsDoNotAssertDenial() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var info = NativeProviderInfo(id: "codex", state: "connected", models: ["base"], account: "test", version: "1")
        func denied(_ allowed: Bool?, age: Int = 0, reset: UInt64? = nil) -> Bool {
            info.usage = NativeAccountUsage(observedAtMs: UInt64(1_800_000_000_000 - age), allowed: allowed,
                primary: 100, secondary: nil, primaryResetAt: reset, secondaryResetAt: nil,
                primaryMinutes: 60, secondaryMinutes: nil)
            return info.denialExpiry(now: now) != nil
        }
        #expect(denied(false, age: 59_999))
        #expect(!denied(false, age: 60_000))
        #expect(!denied(false, age: -1))
        #expect(!denied(false, reset: 1_800_000_000))
        #expect(!denied(true))
        #expect(!denied(nil))
        info.account = nil
        #expect(!denied(false))
    }

    @Test func denialPreservesDraftAndHoldWithoutInterruptingOtherAccounts() async throws {
        var agent = ChatFixture.agent()
        let held = NativeQueueItem(id: "first", text: "before", held: true)
        agent.queue = [held]
        let (host, chat, peer) = await start(agent)
        defer { try? FileManager.default.removeItem(at: host.home.deletingLastPathComponent()) }
        let drafts = chat.drafts.drafts(for: agent.target)
        drafts.draft.text = "pending"
        drafts.beginEditing(held)
        drafts.current.text = "unsaved change"
        #expect(chat.providerReady(agent))
        #expect(!chat.canSend(agent))
        #expect(chat.canManageQueue(agent.target))
        for mode in ["queue", "steer"] {
            await #expect(throws: ChatFailure.self) {
                try await chat.send("blocked", attachments: [], target: agent.target, mode: mode)
            }
        }
        await #expect(throws: ChatFailure.self) {
            try await chat.edit(held, target: agent.target, text: "blocked", attachments: [])
        }
        let snapshot = try #require(host.snapshot)
        let item = TaskCreationItem(text: "test", provider: "codex", model: "base")
        #expect(item.issue(in: snapshot) == UsageDenialNotice.message)
        #expect(TaskCreationItem(text: "other", provider: "claude", model: "other").issue(in: snapshot) == nil)
        #expect(await peer.writes.isEmpty)
        let other = try #require(snapshot.agents.last)
        #expect(other.provider == "claude" && chat.canSend(other))
        #expect(TaskCreationItem(text: "review", role: .reviewer, provider: "claude", model: "other").issue(in: snapshot) != nil)
        try await chat.send("other", attachments: [], target: other.target, mode: "queue")
        #expect(!chat.canSend(agent))
        let connections = ProviderConnections()
        connections.bind(host: host)
        await connections.refreshUsage(.codex)
        #expect(chat.canSend(agent))
        #expect(drafts.heldID == held.id)
        #expect(drafts.current.text == "unsaved change")
        #expect(drafts.draft.text == "pending")
        #expect(await peer.writes == ["send", "refresh_usage"])
    }

    @Test func pausedEditAndResumeUseOnlyReviewedBinding() async throws {
        var agent = ChatFixture.agent(state: "interrupted", turn: nil)
        agent.paused = true
        agent.reason = "Review the connected account before resuming saved work."
        let held = NativeQueueItem(id: "saved", text: "pending", held: true)
        agent.queue = [held]
        let (host, chat, peer) = await start(agent)
        #expect(AgentResume(agent.target, in: host.snapshot) == nil)
        try await chat.edit(held, target: agent.target, text: "still paused", attachments: [])
        await peer.permit()
        await host.refresh()
        let original = try #require(AgentResume(agent.target, in: host.snapshot))
        #expect(original.review?.contains("ChatGPT") == true)
        #expect(original.review?.contains("private-binding") == false)
        await #expect(throws: NativeHostError.self) { try await chat.resume(agent.target) }
        await peer.switchAccount()
        await host.refresh()
        await #expect(throws: NativeHostError.self) { try await chat.resume(agent.target, reviewed: original) }
        let current = try #require(AgentResume(agent.target, in: host.snapshot))
        try await chat.resume(agent.target, reviewed: current)
        #expect(await peer.resumeAccount == "replacement")
        #expect(await peer.writes == ["edit", "resume"])
    }

    @Test func accountChangeDuringAttachmentRegistrationRefusesSteer() async throws {
        let agent = ChatFixture.agent()
        let (host, chat, peer) = await start(agent)
        let root = host.home.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        await peer.permit()
        await host.refresh()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "example.txt")
        try "note".write(to: file, atomically: true, encoding: .utf8)
        let attachment = try ChatAttachmentStore(home: host.home).importAttachment(.file(file))
        await #expect(throws: ChatFailure.self) {
            try await chat.send("don't switch", attachments: [attachment], target: agent.target, mode: "steer")
        }
        #expect(await peer.writes == ["add_attachment", "remove_attachment"])
    }
}
