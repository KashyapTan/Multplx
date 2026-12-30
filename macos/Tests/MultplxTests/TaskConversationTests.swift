import CryptoKit
import SwiftUI
import Testing
@testable import Multplx

@MainActor
private func withTaskConversation(_ worker: NativeAgent, questions: [NativeQuestion] = [],
                                  prepare: (URL) throws -> Void = { _ in },
                                  run: (Workspace, ChatPeer) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    try prepare(root)
    let peer = ChatPeer(ChatFixture.projection([ChatFixture.agent(), worker], questions: questions))
    let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
    let domain = "TaskConversation.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: domain))
    defer { defaults.removePersistentDomain(forName: domain) }
    let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
    await workspace.reconcile()
    let key = PortfolioTask.key(for: worker.target)
    let task = try #require(workspace.store.snapshot?.tasks.first(where: { $0.id == key }))
    try #require(task.nativeTarget == worker.target && task.canMessage && workspace.store.hasLiveProjection)
    workspace.showTask(key)
    try await run(workspace, peer)
}

extension NativeSessionTests {
    @Test @MainActor func openingTasksNeverRestoresOrReplaysAnOldManualDraft() async throws {
        let worker = ChatFixture.agent("reader")
        let target = ChatFixture.agent().target
        let identity = try JSONSerialization.jsonObject(with: JSONEncoder().encode(target))
        func batch(_ id: String) -> [String: Any] {
            let item: [String: Any] = ["id": "item-" + id, "name": "", "text": "Private " + id,
                                       "role": "researcher", "provider": "codex", "model": "test-model",
                                       "holdSeconds": 0]
            return ["id": id, "target": identity, "items": [item]]
        }
        let archive: [String: Any] = ["draft": batch("draft"), "pending": [batch("earlier")]]
        let marker = try JSONSerialization.data(withJSONObject: archive)
        let hash = SHA256.hash(data: Data(target.homeID.utf8)).map { String(format: "%02x", $0) }.joined()
        try await withTaskConversation(worker, prepare: { root in
            let directory = root.appending(path: "TaskDrafts")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let file = directory.appending(path: hash + ".json")
            try #require(FileManager.default.createFile(atPath: file.path, contents: marker,
                                                        attributes: [.posixPermissions: 0o600]))
        }) { workspace, peer in
            let archive = workspace.host.home.deletingLastPathComponent().appending(path: "TaskDrafts")
            let file = archive.appending(path: hash + ".json")
            let snapshot = try #require(workspace.store.snapshot)
            let header = TaskBoardToolbar(snapshot: snapshot, store: workspace.store, readOnly: false,
                                          filter: .constant(TaskFilter()), previews: workspace.filePreviews)
            let view = HostedView(header.environment(\.accessibilityEnabled, true), width: 770, height: 62)
            defer { view.close() }
            try await view.wait(for: "task toolbar") { view.inboxButton("task-project-picker") != nil }
            #expect(!view.widgetElements().contains { $0.label == "New Task" || $0.id == "taskCreation.open" })
            workspace.showTasks()
            await workspace.host.refresh()
            #expect(view.window.attachedSheet == nil)
            #expect(try Data(contentsOf: file) == marker)
            #expect(try FileManager.default.contentsOfDirectory(atPath: archive.path) == [file.lastPathComponent])
            #expect(await peer.writes.isEmpty)
        }
    }

    @Test @MainActor func compactTaskWidgetOpensTheBoardAtThatCardWithoutPresentingAReader() async throws {
        let worker = ChatFixture.agent("reviewer")
        try await withTaskConversation(worker) { workspace, peer in
            let snapshot = try #require(workspace.store.snapshot)
            workspace.sheet = nil
            workspace.selected = nil
            workspace.filter = TaskFilter(search: "other work")
            let size = CGSize(width: 300, height: 144)
            let context = WidgetContext(workspace: workspace, snapshot: snapshot, size: size,
                                        collapsed: false, stale: false)
            let view = HostedView(TasksWidget(context: context), width: size.width, height: size.height)
            defer { view.close() }
            try await view.wait(for: "compact task list") {
                view.views(NSScrollView.self).first?.documentView?.bounds.isEmpty == false
            }
            let document = try #require(view.views(NSScrollView.self).first?.documentView)
            let first = CGPoint(x: document.bounds.midX, y: document.bounds.minY + 13)
            try view.click(document.convert(first, to: view.host))
            try await view.wait(for: "same task on the board") {
                workspace.sheet?.id == WorkspaceSheet.tasks.id &&
                    workspace.selected == PortfolioTask.key(for: worker.target)
            }
            #expect(workspace.filter == TaskFilter())
            #expect(view.window.attachedSheet == nil)
            #expect(await peer.writes.isEmpty)
        }
    }

    @Test @MainActor func taskMessageOpensSharedChatAndRetainsDraftAcrossProvenFollowUp() async throws {
        let main = ChatFixture.agent()
        let worker = ChatFixture.agent("writer", state: "completed", turn: nil)
        try await withTaskConversation(worker) { workspace, peer in
            let chat = workspace.chat
            let editor = chat.drafts.drafts(for: worker.target).draft
            editor.text = "Continue this review"
            let snapshot = try #require(workspace.store.snapshot)
            let task = try #require(snapshot.tasks.first { $0.nativeTarget == worker.target })
            let card = TaskBoardCard(task: task, selected: true, toggle: {},
                                     chat: { workspace.openTaskChat(task, in: snapshot) })
            let view = HostedView(card.environment(\.accessibilityEnabled, true), width: 290, height: 150)
            defer { view.close() }
            try await view.wait(for: "one chat link alongside the model") {
                view.inboxButton("task-view-agent") != nil && view.inboxButton("task-model-" + task.key) != nil
            }
            let buttons = view.widgetElements().filter { $0.role == .button }
            #expect(Set(buttons.map(\.id)) == ["task-row-" + task.key, "task-view-agent"])
            let button = try #require(view.inboxButton("task-view-agent"))
            #expect(button.accessibilityRole?() == .button)
            #expect(button.accessibilityLabel?() == "Open chat")
            // AppKit exposes the content of static text through AXValue.
            // The signed UI tests also accept an exact AXLabel on other OS versions.
            let metadata = try #require(view.widgetElements().first { $0.id == "task-model-" + task.key })
            let expected = "Codex, Model not reported"
            #expect(metadata.role == .staticText)
            #expect(metadata.value == expected || metadata.label == expected)
            let frame = try #require(button.accessibilityFrame?())
            let info = try #require(metadata.frame)
            #expect(info.maxX <= frame.minX)
            let rect = view.host.convert(view.window.convertFromScreen(frame), from: nil)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            try #require(!rect.isEmpty && view.host.bounds.contains(center))
            try view.click(center)
            try await view.wait(for: "Shared Chat for the original worker") {
                workspace.sheet?.agent?.node.hostAgent?.target == worker.target
            }
            let selection = try #require(workspace.sheet?.agent)
            #expect(workspace.chatSelection.selectedWorker?.task.nativeTarget == worker.target)
            #expect(editor.text == "Continue this review")
            #expect(await peer.writes.isEmpty)

            let id = UUID().uuidString
            var next = ChatFixture.agent("writer", revision: worker.target.revision + 1)
            next.followUpMessageID = id
            next.messages = [.init(id: id, role: "user", text: editor.text, status: "completed")]
            await peer.afterWrite(ChatFixture.projection([main, next], cursor: 3))
            let send = try chat.enqueue(editor.text, attachments: [], target: worker.target,
                                        mode: "queue", id: id, from: editor)
            editor.text = "Keep the next draft"
            try await send.value
            #expect(workspace.sheet?.agent === selection)
            #expect(chat.displayedAgent(for: worker.target) == next)
            #expect(chat.drafts.drafts(for: next.target).draft === editor)
            #expect(editor.text == "Keep the next draft")
            #expect(!workspace.showAgent(worker.target))
            let current = try #require(workspace.store.snapshot)
            let matches = TaskBoard(snapshot: current).lanes.flatMap(\.tasks).filter { $0.key == task.key }
            #expect(matches.count == 1 && matches.first?.nativeTarget == next.target)
            workspace.showTask(task.key)
            workspace.openTaskChat(task, in: snapshot)
            #expect(workspace.sheet?.id == WorkspaceSheet.tasks.id)
            let writes = await peer.writes
            #expect(writes.map(\.op) == ["send"])
            #expect(writes.first?.target == worker.target)
            #expect(writes.first?.id == id)
        }
    }

    @Test @MainActor func taskQuestionSharesChoicesDraftAndUnconfirmedDeliveryLock() async throws {
        let worker = ChatFixture.agent("writer", state: "blocked", turn: nil)
        let question = NativeQuestion(id: "region", target: worker.target, kind: "question", text: "Which region?",
                                      status: "pending", choices: ["West", "East"])
        try await withTaskConversation(worker, questions: [question]) { workspace, peer in
            let chat = workspace.chat
            try #require(chat.inboxDecisions.canRespond(question, via: chat))
            let snapshot = try #require(workspace.store.snapshot)
            let task = try #require(snapshot.tasks.first { $0.nativeTarget == worker.target })
            workspace.openTaskChat(task, in: snapshot)
            try #require(workspace.sheet?.agent?.node.hostAgent?.target == worker.target)
            let request = ChatPromptView(question: question, agent: worker, controller: chat)
                .environment(\.accessibilityEnabled, true)
            chat.saveReplyDraft("West", for: question)
            do {
                let view = HostedView(request, width: 540, height: 360)
                defer { view.close() }
                try await view.wait(for: "Earlier reply available") {
                    view.inboxButton("chat-answer") != nil
                        && view.views(ComposerPasteEditor.self).contains {
                            $0.isEditable && $0.accessibilityIdentifier() == "chat-answer-field" && $0.string == "West"
                        }
                }
                try await view.pressInboxButton("chat-choice-1")
                try await view.wait(for: "Choice saved to Chat") { chat.replyDraft(for: question) == "East" }
                #expect(await peer.writes.isEmpty)
            }
            workspace.showTask(task.key)
            workspace.openTaskChat(task, in: snapshot)
            try #require(workspace.sheet?.agent?.node.hostAgent?.target == worker.target)
            await peer.loseReply()
            let reopened = HostedView(request, width: 540, height: 360)
            defer { reopened.close() }
            try await reopened.wait(for: "Saved choice available after reopening") {
                reopened.inboxButton("chat-answer") != nil
                    && reopened.views(ComposerPasteEditor.self).contains {
                        $0.isEditable && $0.accessibilityIdentifier() == "chat-answer-field" && $0.string == "East"
                    }
            }
            try await reopened.pressInboxButton("chat-answer")
            try await reopened.wait(for: "Unconfirmed answer requires a delivery check") {
                if case .check = chat.inboxDecisions.phase(question) { return true }
                return false
            }
            let retried = await chat.inboxDecisions.submit(.answer("West"), for: question, via: chat)
            #expect(!retried)
            let writes = await peer.writes
            #expect(writes.map(\.op) == ["answer"])
            #expect(writes.first?.target == worker.target)
            #expect(writes.first?.questionID == question.id)
            #expect(writes.first?.text == "East")
        }
    }
}
