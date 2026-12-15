import Foundation
import Testing
@testable import Multplx

@Test @MainActor func historySearchIncludesAllProvidersAndExcludesInternalDetails() {
    let main = ChatFixture.agent()
    var writer = ChatFixture.agent("Writer", provider: "claude")
    writer.messages = [
        .init(id: "one", role: "user", text: "Release FAQ", status: "saved"),
        .init(id: "two", role: "system", text: "Internal", status: "completed")
    ]
    let checker = ChatFixture.agent("Dates", provider: "cursor")
    let agents = [main, writer, checker]
    #expect(ConversationHistory.filtered(agents, search: "") == agents)
    #expect(ConversationHistory.filtered(agents, search: "claude") == [writer])
    #expect(ConversationHistory.filtered(agents, search: "faq") == [writer])
    #expect(ConversationHistory.filtered(agents, search: "DATES") == [checker])
    #expect(ConversationHistory.filtered(agents, search: "internal").isEmpty)
}

@Test @MainActor func workerSelectionKeepsDraftOnTheOriginalAssignmentAcrossTurns() async throws {
    let main = ChatFixture.agent()
    let writer = ChatFixture.agent("writer")
    let other = ChatFixture.agent("other")
    let snapshot = ChatFixture.projection([main, writer, other])
    let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let portfolio = try PortfolioSnapshot(native: snapshot, home: home)
    let chat = ChatController()
    let host = NativeHostStore(home: home.appending(path: "Workspace"), transport: ChatPeer(snapshot))
    chat.bind(host: host)
    chat.drafts.drafts(for: nil).draft.text = "Main draft"
    await host.refresh()
    var selection = ChatSelection()
    let tasks = portfolio.tasks.compactMap { task in
        task.nativeTarget.map { _ in WorkerChatTarget(task: task, statePath: portfolio.statePath) }
    }
    let first = try #require(tasks.first { $0.task.nativeTarget == writer.target })
    let second = try #require(tasks.first { $0.task.nativeTarget == other.target })
    selection.select(first)
    #expect(selection.selectedWorker?.id == first.id)
    chat.drafts.drafts(for: writer.target).draft.text = "Writer only"
    selection.hasWorkerDraft = true
    let switched = selection.select(second, in: chat)
    try #require(switched)
    #expect(selection.selectedWorker?.id == second.id)
    #expect(!selection.hasWorkerDraft)
    #expect(chat.drafts.drafts(for: other.target).draft.text.isEmpty)
    selection.showPrimary()
    #expect(chat.drafts.drafts(for: main.target).draft.text == "Main draft")
    #expect(chat.drafts.drafts(for: ChatFixture.agent("writer", turn: "next").target).draft.text == "Writer only")
    #expect(chat.drafts.drafts(for: ChatFixture.agent("writer", revision: 3).target).draft.text.isEmpty)
}

@Test @MainActor func lateDraftReportsCannotClearAnInterruptedWorkerOrChangePrimary() throws {
    let tasks = try AgentFixture.portfolio().tasks
    let worker = WorkerChatTarget(task: try #require(tasks.first), statePath: "/original")
    var selection = ChatSelection()
    var primary = false
    let oldPrimary = selection.routeID
    selection.reportDraft(true, route: oldPrimary) { primary = $0 }
    let selected = selection.select(worker)
    try #require(selected)
    let oldWorker = selection.routeID
    selection.reportDraft(true, route: oldWorker) { primary = $0 }
    // The hidden primary composer reports disappearance after worker mount.
    selection.reportDraft(false, route: oldPrimary) { primary = $0 }
    #expect(primary && selection.hasWorkerDraft)
    selection.showPrimary()
    selection.showPrimary()
    #expect(selection.worker == nil)
    #expect(selection.interruptedWorker?.task.nativeTarget == worker.task.nativeTarget)
    selection.reportDraft(false, route: oldWorker) { primary = $0 }
    #expect(primary && selection.hasWorkerDraft)
    let newPrimary = selection.routeID
    selection.reportDraft(false, route: newPrimary) { primary = $0 }
    #expect(!primary && selection.hasWorkerDraft)
    let restored = selection.select(worker)
    try #require(restored)
    selection.reportDraft(false, route: oldWorker) { primary = $0 }
    selection.reportDraft(false, route: newPrimary) { primary = $0 }
    #expect(!primary && selection.hasWorkerDraft)
    #expect(selection.selectedWorker?.statePath == "/original")
    selection.reportDraft(false, route: selection.routeID) { primary = $0 }
    #expect(!selection.hasWorkerDraft)
}

@Test @MainActor func staleHistoryAndNewWorkerAttemptsCannotReplayAnInterruptedDraft() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.appending(path: "Workspace")
    let old = try AgentFixture.portfolio()
    let projection = AgentFixture.snapshot(generation: 2)
    let peer = ChatPeer(projection)
    let host = NativeHostStore(home: home, transport: peer)
    let workspace = Workspace(demo: true, host: host)
    workspace.chat.bind(host: host)
    await workspace.chat.refresh()

    func worker(_ portfolio: PortfolioSnapshot) throws -> WorkerChatTarget {
        let task = try #require(portfolio.tasks.first { $0.nativeTarget?.conversationID == "leaf" })
        return WorkerChatTarget(task: task, statePath: portfolio.statePath)
    }
    let first = try worker(old)
    let next = try worker(PortfolioSnapshot(native: projection, home: home))
    let previous = try #require(first.task.nativeTarget)
    let current = try #require(next.task.nativeTarget)
    #expect(first.id == next.id && previous.generation != current.generation)

    let selected = workspace.chatSelection.select(first)
    try #require(selected)
    let original = workspace.chat.drafts.drafts(for: previous)
    original.draft.text = "For the original reviewer only"
    original.draft.deliveryID = "unknown-outcome"
    workspace.chatSelection.hasWorkerDraft = true
    workspace.openNotice(task: nil)
    #expect(!workspace.showConversation(first))
    #expect(workspace.chatSelection.selectedWorker == nil)
    #expect(workspace.chatSelection.interruptedWorker?.task.nativeTarget == previous)
    let unverified = workspace.chatSelection.select(next)
    #expect(!unverified)
    #expect(workspace.chatSelection.interruptedWorker?.task.nativeTarget == previous)
    // A stale picker must not clear the retained recipient. A failed
    // draft save must not allow a fresh attempt to take its place, either.
    let draftDirectory = root.appending(path: "Drafts")
    let archive = try #require(FileManager.default.contentsOfDirectory(at: draftDirectory,
        includingPropertiesForKeys: nil).first)
    let backup = root.appending(path: "backup")
    try FileManager.default.moveItem(at: archive, to: backup)
    #expect(!workspace.showConversation(next))
    #expect(workspace.chatSelection.interruptedWorker?.task.nativeTarget == previous)
    #expect(workspace.chatSelection.selectedWorker == nil)
    try FileManager.default.moveItem(at: backup, to: archive)
    try #require(workspace.showConversation(next))
    #expect(workspace.chatSelection.selectedWorker?.task.nativeTarget == current)
    #expect(workspace.chat.drafts.drafts(for: current).draft.text.isEmpty)
    #expect(!workspace.showConversation(first))
    #expect(workspace.chatSelection.selectedWorker?.task.nativeTarget == current)
    let reopened = ChatDraftShelf()
    reopened.bind(home: home)
    #expect(reopened.drafts(for: previous).draft.text == "For the original reviewer only")
    #expect(reopened.drafts(for: previous).draft.deliveryID == "unknown-outcome")
    #expect(await peer.writes.isEmpty)
}
