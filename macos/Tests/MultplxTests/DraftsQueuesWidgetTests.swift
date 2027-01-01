import Foundation
import SwiftUI
import Testing
@testable import Multplx

@MainActor struct DraftsQueuesWidgetTests {
    @Test(arguments: [false, true])
    func pendingAndSavedPositionsUseTheSameDistinctThreadLabels(resume: Bool) async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var state = AgentFixture.snapshot()
        state.questions = []
        state.agents = [state.agents[0]]
        for number in [1234, 5678] {
            var worker = AgentFixture.sidebarThread(number, title: "New conversation")
            worker.queue = [.init(id: "item-\(number)", text: "Private draft", held: false, routed: false)]
            state.agents.append(worker)
        }
        let host = NativeHostStore(home: AgentFixture.home, transport: ChatPeer(state))
        await host.refresh()
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        for agent in state.agents.dropFirst() {
            let point = ResumePoint(id: ResumePoint.key(agent, in: state), tab: AgentWorkspaceTab.timeline.rawValue,
                                    message: nil, date: Date(timeIntervalSince1970: 1_800_000_000))
            workspace.resumePoints.record(point, defaults: defaults)
        }
        let context = WidgetContext(workspace: workspace, snapshot: try #require(workspace.store.snapshot),
                                    size: CGSize(width: 272, height: 204), collapsed: false, stale: false)
        let widget = resume ? AnyView(ResumePointsWidget(context: context)) : AnyView(DraftsQueuesWidget(context: context))
        let view = HostedView(widget.environment(\.accessibilityEnabled, true), width: 272, height: 204)
        defer { view.close() }
        try await view.wait(for: "both thread links") {
            view.widgetElements().filter { $0.label.hasPrefix("New conversation") }.count == 2
        }
        let links = view.widgetElements().map(\.label)
        #expect(links.contains("New conversation · 1234"))
        #expect(links.contains("New conversation · 5678"))
        #expect(!links.contains { $0.contains("Private draft") })
    }

    @Test func pendingReplyCountsCheckEachPendingQuestionOnceAndPreserveExactTargets() {
        let current = ChatFixture.agent("worker").target
        let previous = ChatFixture.agent("worker", revision: 1).target
        let questions = [
            NativeQuestion(id: "q", target: current, kind: "question", text: "X", status: "pending"),
            NativeQuestion(id: "q2", target: current, kind: "question", text: "Y", status: "pending"),
            NativeQuestion(id: "q", target: previous, kind: "question", text: "Z", status: "pending"),
            NativeQuestion(id: "empty", target: current, kind: "question", text: "A", status: "pending"),
            NativeQuestion(id: "old", target: current, kind: "question", text: "B", status: "answered")
        ]
        var lookups = [String]()
        let replies = DraftsQueuesRow.replyCounts(questions) { question in
            lookups.append(question.id)
            return question.id != "empty"
        }
        #expect(lookups == ["q", "q2", "q", "empty"])
        #expect(replies == [current: 2, previous: 1])
    }

    @Test func countsUnopenedArchivesWithoutBindingOrWritingDrafts() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = ChatDraftShelf(directory: directory)
        let agent = ChatFixture.agent("helper")
        let key = ChatDraftKey(agent.target)
        let drafts = first.drafts(for: agent.target)
        drafts.draft.text = "Unsent private text"
        drafts.beginEditing(NativeQueueItem(id: "held", text: "Private queue text", held: true))
        let url = try key.file(in: directory)
        let bytes = try Data(contentsOf: url)
        let restarted = ChatDraftShelf(directory: directory)
        let newer = ChatDraftKey(ChatFixture.agent("helper", revision: 3).target)
        let unopened = try await restarted.unreadArchives([key, newer]).read()
        #expect(unopened[key] == DraftCounts(count: 1, heldID: "held"))
        #expect(unopened[newer] == DraftCounts())
        #expect(restarted.loadedCounts(key) == nil)
        #expect(try Data(contentsOf: url) == bytes)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        let privateFailure = try await restarted.unreadArchives([key]).read()
        #expect(privateFailure[key]?.storageProblem == true)
    }

    @Test func countsUseWordsAndOmitEmptyCategories() {
        #expect(DraftsQueuesRow.summary(drafts: 0, queued: 1) == "1 queued")
        #expect(DraftsQueuesRow.summary(drafts: 1, queued: 0) == "1 draft")
        #expect(DraftsQueuesRow.summary(drafts: 2, queued: 3) == "2 drafts, 3 queued")
        var agent = ChatFixture.agent()
        agent.queue = [NativeQueueItem(id: "a", text: "Sensitive message", held: true, routed: false)]
        let row = DraftsQueuesRow(agent: agent, counts: DraftCounts(), replies: 0)
        #expect(row.detail == "1 queued, Held for editing")
    }

    @Test func countsHeldAndDetachedEditsOnceWithoutCopyingText() {
        var agent = ChatFixture.agent()
        agent.queue = [NativeQueueItem(id: "held", text: "secret", held: true),
                       NativeQueueItem(id: "routed", text: "secret", held: false)]
        agent.queue[0].routed = false
        agent.queue[1].routed = true
        agent.paused = true
        let counts = DraftCounts(count: 2, heldID: "held", storageProblem: true)
        let row = DraftsQueuesRow(agent: agent, counts: counts, replies: 1)
        #expect(row.drafts == 3 && row.queued == 2 && row.routed == 1 && row.held == 1)
        #expect(row.paused && row.storageProblem && !row.detachedEdit)
        #expect(!String(reflecting: row).contains("secret"))
        agent.queue.removeFirst()
        agent.queue[0].routed = nil
        let detached = DraftsQueuesRow(agent: agent, counts: counts, replies: 1)
        #expect(detached.drafts == 4 && detached.queued == 1 && detached.unknown == 1)
        #expect(detached.detachedEdit)
    }
}
