import SwiftUI
import Testing
@testable import Multplx

extension NativeSessionTests {
    @Test @MainActor func mountedChatPreservesRejectedPrimaryDraftDuringAnIndependentWorkerSend() async throws {
        let fixture = try ChatProviderFixture()
        try await fixture.bind(webSocket: true)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status == .ready && controller.messages.count == 2 })

        let data = Data("""
        {"snapshot":{"mx_home":"/fixture","portfolio":{"schema":"mx-portfolio.v1","tasks":[
          {"key":"/fixture#task:review","id":"review","title":"Fixture review","state":"running","role":"implementer",
           "owner":{"home":"/fixture","state":"/fixture/state"},"brief":{"revision":2},
           "attempt":{"id":"attempt-review","generation":1},
           "sessions":[{"provider":"tmux","endpoint":"session:review","current":true,"attempt_id":"attempt-review"}]}
        ]}}}
        """.utf8)
        let snapshot = try PortfolioSnapshot.decode(data)
        let worker = try #require(snapshot.tasks.first)
        let target = WorkerChatTarget(task: worker, statePath: nil)
        @Bindable var workspace = Workspace(demo: true)
        var primaryDraft = false
        var workerMessages: [String] = []
        let view = HostedView(ChatView(
            controller: controller, snapshot: snapshot, sidebarVisible: .constant(true), project: .constant(nil),
            showAgents: { _ in }, refresh: {}, onWorkerMessage: { text, recipient, files in
                guard case .managedTask(let task) = recipient else {
                    Issue.record("Worker draft was sent to the primary conversation")
                    return
                }
                #expect(files.isEmpty)
                #expect(task.chatRoute?.endpoint == "session:review")
                workerMessages.append(text)
            }, extendsTitlebar: false, isSelected: true,
            hasDraft: Binding(get: { primaryDraft }, set: { primaryDraft = $0 }), selection: $workspace.chatSelection
        ).environmentObject(controller).environment(workspace.store), width: 880, height: 590)
        defer { view.close() }
        func editor(_ id: String) -> NSTextView? {
            view.views(NSTextView.self).first { $0.accessibilityIdentifier() == id && $0.isEditable }
        }
        func enter(_ message: String, in field: NSTextView) {
            field.insertText(message, replacementRange: NSRange(location: 0, length: field.string.utf16.count))
        }
        func send(_ field: NSTextView, primary: Bool) throws {
            view.host.layoutSubtreeIfNeeded()
            let bounds = field.convert(field.bounds, to: view.host)
            let point = primary ? CGPoint(x: bounds.maxX - 11, y: bounds.maxY + 30)
                                : CGPoint(x: bounds.maxX + 23, y: bounds.midY)
            try view.click(point)
        }

        try await view.wait(for: "primary editor") { editor("chat-composer") != nil }
        let root = try #require(editor("chat-composer"))
        enter("rejected", in: root)
        try await view.wait(for: "edited primary") { primaryDraft }
        try send(root, primary: true)
        try await view.wait(for: "rejected request") {
            fixture.calls("turn/start").count == 1 && !controller.sendingMessage && root.isEditable
        }
        #expect(root.string == "rejected")
        #expect(primaryDraft)
        let switched = workspace.chatSelection.select(target)
        try #require(switched)
        try await view.wait(for: "worker editor") { editor("worker-composer") != nil }
        let agent = try #require(editor("worker-composer"))
        #expect(!root.isEditable)
        #expect(agent.string.isEmpty)
        enter("Review the result", in: agent)
        try await view.wait(for: "worker draft") { workspace.chatSelection.hasWorkerDraft }
        try send(agent, primary: false)
        try await view.wait(for: "accepted worker message") { !workspace.chatSelection.hasWorkerDraft }
        #expect(workerMessages == ["Review the result"])
        #expect(fixture.calls("turn/start").count == 1)

        workspace.chatSelection.showPrimary()
        try await view.wait(for: "restored primary") { editor("chat-composer") === root }
        #expect(root.string == "rejected")
        enter("Send from the Mac app", in: root)
        try send(root, primary: true)
        try await view.wait(for: "streamed primary reply") {
            controller.messages.last?.text == "Streamed reply from the fixture." && !primaryDraft
        }
        #expect(root.string.isEmpty)
        #expect(fixture.calls("turn/start").count == 2)
        #expect(!controller.messages.contains { $0.text == "Review the result" })
    }

    @Test @MainActor func mountedPromptsDeclineACommandAndAnswerOnlyTheCurrentQuestion() async throws {
        let fixture = try ChatProviderFixture()
        try await fixture.bind(webSocket: true)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status == .ready })
        try await controller.send("Review fixture prompts")
        try #require(await chatEventually { controller.pendingPrompts.count == 3 })
        let approval = try #require(controller.pendingPrompts.first)
        let content = ChatPromptView(prompt: approval, controller: controller) { Issue.record("Unexpected console") }
            .frame(width: 520, height: 270, alignment: .bottom)
        let view = HostedView(content, width: 520, height: 270)
        defer { view.close() }
        try await Task.sleep(for: .milliseconds(60))
        try view.click(CGPoint(x: 340, y: 240))
        try await view.wait(for: "remaining question") { controller.pendingPrompts.count == 1 }
        let prompt = try #require(controller.pendingPrompts.first)
        #expect(prompt.id == "n:20")
        let panel = HostedView(ChatPromptView(prompt: prompt, controller: controller) { Issue.record("Unexpected console") }
            .frame(width: 520, height: 270, alignment: .bottom), width: 520, height: 270)
        defer { panel.close() }
        try await panel.wait(for: "answer choices") { !panel.views(NSScrollView.self).isEmpty }
        let choices = try #require(panel.views(NSScrollView.self).first)
        let area = choices.convert(choices.bounds, to: panel.host)
        let submit = CGPoint(x: 440, y: 240)
        try panel.click(submit)
        try panel.click(CGPoint(x: area.midX, y: area.minY + 44))
        try await Task.sleep(for: .milliseconds(60))
        try panel.click(submit)
        try await panel.wait(for: "accepted answer") { fixture.calls("reply").count == 2 }
        let replies = fixture.calls("reply").compactMap { fixture.request($0)?["result"] as? ChatObject }
        #expect(replies.first?["decision"] as? String == "decline")
        let answers = replies.last?["answers"] as? [String: [String: [String]]]
        #expect(answers?["answer"]?["answers"] == ["Use report"])
        #expect(controller.pendingPrompts.isEmpty)
    }

    @Test @MainActor func reportGrowthPreservesTheSameReplyAndCompletesOnce() async throws {
        let fixture = try ChatProviderFixture()
        try await fixture.bind(webSocket: true)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status == .ready })
        try await controller.send("Stream a long report")
        try #require(await chatEventually { controller.messages.last?.text.contains("Report in progress.") == true })
        let partial = try #require(controller.messages.last)
        #expect(controller.isWorking)
        #expect(partial.text.contains("Section 12."))
        #expect(!partial.text.contains("Section 13."))
        try fixture.mark("activity-report")
        try #require(await chatEventually { !controller.isWorking && controller.messages.last?.text.hasSuffix("End of the report.") == true })
        let complete = try #require(controller.messages.last)
        #expect(complete.id == partial.id)
        #expect(complete.text.hasPrefix(partial.text))
        #expect(complete.text.components(separatedBy: "Section ").count == 25)
        #expect(controller.messages.filter { $0.text.contains("Report in progress.") }.count == 1)
    }
}
