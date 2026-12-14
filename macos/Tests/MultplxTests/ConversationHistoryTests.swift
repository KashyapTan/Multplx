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
    selection.select(second)
    #expect(selection.selectedWorker?.id == second.id)
    #expect(chat.drafts.drafts(for: other.target).draft.text.isEmpty)
    selection.showPrimary()
    #expect(chat.drafts.drafts(for: main.target).draft.text == "Main draft")
    #expect(chat.drafts.drafts(for: ChatFixture.agent("writer", turn: "next").target).draft.text == "Writer only")
    #expect(chat.drafts.drafts(for: ChatFixture.agent("writer", revision: 3).target).draft.text.isEmpty)
}
