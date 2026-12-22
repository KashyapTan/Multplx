import SwiftUI
import Testing
@testable import Multplx

private actor IntakeSurfacePeer: NativeHostTransport {
    var turn: String?
    var requests: [Data] = []
    var cursor: UInt64 = 4
    let loseReceipt: Bool
    private var notify: (@Sendable (NativeHostChange) -> Void)?
    private var held = false

    func holdRefresh(announce: Bool) {
        held = true
        if announce {
            cursor += 1
            notify?(.changed(owner: "owner", cursor: cursor))
        }
    }

    func resumeRefresh() { held = false }

    init(loseReceipt: Bool) { self.loseReceipt = loseReceipt }
    func advance() { turn = "next-turn" }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        notify = observe
        let fields = try #require(try JSONSerialization.jsonObject(with: request) as? [String: Any])
        switch fields["op"] as? String {
        case "hello", "snapshot":
            let deadline = ContinuousClock.now + .seconds(4)
            while held && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            let target = NativeTarget(homeID: "root", ownerID: "owner", epoch: 1, conversationID: "main", taskID: "main",
                                      attemptID: "attempt", generation: 1, revision: 1, executionID: "exec",
                                      sessionID: "session", turnID: turn)
            let main = NativeAgent(target: target, name: "Intake", role: "orchestrator", provider: "codex",
                                   state: turn == nil ? "idle" : "busy", requestedModel: "preferred")
            let snapshot = NativeHostSnapshot(ownerID: "owner", homeID: "root", cursor: cursor, service: "foreground",
                readOnly: false, observedAtMs: 1, agents: [main], providers: [
                    NativeProviderInfo(id: "claude", state: "connected", models: ["other", "alternate"],
                                   account: "fixture", version: "1", authSource: "private", supportsPrivateLogin: true,
                                   roles: TaskCreationRole.allCases.map(\.rawValue)),
                    NativeProviderInfo(id: "codex", state: "connected", models: ["first", "preferred"],
                                   account: "fixture", version: "1", authSource: "private", supportsPrivateLogin: true,
                                   roles: TaskCreationRole.allCases.map(\.rawValue))
                ], projects: [NativeProject(id: "checkout", name: "Example", path: "/example")])
            let body = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot))
            return try JSONSerialization.data(withJSONObject: ["v": 1, "id": id, "type": "snapshot", "snapshot": body])
        case "batch":
            requests.append(request)
            if loseReceipt { throw NativeHostError.disconnected }
        case "inspect_batch":
            requests.append(request)
        default: throw NativeHostError.invalidFrame
        }
        cursor += 1
        return Data(#"{"v":1,"id":"\#(id)","type":"receipt","cursor":\#(cursor),"status":"saved","message":"Saved"}"#.utf8)
    }
}

@MainActor
private struct IntakeSheetFixture {
    let peer: IntakeSurfacePeer
    let host: NativeHostStore
    let directory = FileManager.default.temporaryDirectory.appending(path: "task-surface-\(UUID())")

    init(loseReceipt: Bool = false) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        peer = IntakeSurfacePeer(loseReceipt: loseReceipt)
        host = NativeHostStore(home: directory.appending(path: "Workspace"), transport: peer)
        await host.refresh()
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func saved() -> TaskCreationModel {
        let model = TaskCreationModel()
        model.open(host)
        return model
    }

    func seed(_ item: TaskCreationItem) async throws {
        let model = saved()
        var batch = try #require(model.draft)
        batch.items = [item]
        model.edit(batch)
        try #require(await model.finish())
        try #require(model.storageProblem == nil)
    }

    func render() -> HostedView<some View> {
        HostedView(TaskCreationSheet().environment(host).environment(\.accessibilityEnabled, true).frame(width: 1080, height: 760), width: 1080, height: 760)
    }
}


// Keep the 660 × 570 sheet centered in the fixed test canvas. The custom
// SwiftUI buttons are drawn content, not NSButtons. Dispatch clicks only in
// the hosted window, and check the actual editor, saved draft and wire body.
private extension HostedView {
    var briefEditor: NSTextView? { views(NSTextView.self).first { $0.isEditable && !$0.isFieldEditor } }

    func typeBrief(_ text: String) async throws {
        try await wait(for: "brief editor") { briefEditor != nil }
        let editor = try #require(briefEditor)
        editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        try await wait(for: "entered brief") { briefEditor?.string == text }
    }

    func submitTasks() throws { try click(CGPoint(x: 794, y: 627)) }
}

@Suite(.serialized) @MainActor
struct TaskCreationSurfaceTests {
    @Test func emptyBriefStaysInEditorAndOneSubmissionUsesMainModel() async throws {
        let fixture = try await IntakeSheetFixture()
        defer { fixture.remove() }
        let view = fixture.render()
        defer { view.close() }

        try await view.wait(for: "empty researcher form") {
            view.briefEditor?.string == "" && view.views(NSStepper.self).count == 1
        }
        try view.submitTasks()
        await Task.yield()
        #expect(await fixture.peer.requests.isEmpty)
        try await view.typeBrief("Compare launch dates\nList discrepancies")
        try await view.wait(for: "saved brief") { fixture.saved().draft?.items.first?.title == "Compare launch dates" }
        try view.submitTasks()
        try view.submitTasks()
        try await view.wait(for: "delivery review") { fixture.host.snapshot?.cursor == 5 && view.briefEditor == nil }
        let requests = await fixture.peer.requests
        try #require(requests.count == 1)
        let request = try #require(try JSONSerialization.jsonObject(with: requests[0]) as? [String: Any])
        let items = try #require(request["items"] as? [[String: Any]])
        #expect(request["op"] as? String == "batch")
        #expect(items.first?["name"] as? String == "Compare launch dates")
        #expect(items.first?["provider"] as? String == "codex")
        #expect(items.first?["model"] as? String == "preferred")
        #expect(items.first?["role"] as? String == "researcher")
        #expect(items.first?["project_id"] == nil)
    }

    @Test func closingWithoutSubmissionPreservesTypedNameAndTimedWait() async throws {
        let fixture = try await IntakeSheetFixture()
        defer { fixture.remove() }
        do {
            let view = fixture.render()
            defer { view.close() }
            try await view.typeBrief("Check the dates")
            try await view.wait(for: "brief save") { fixture.saved().draft?.items.first?.text == "Check the dates" }
            let name = try #require(view.views(NSTextField.self).first { $0.isEditable && $0.frame.width > 200 })
            name.stringValue = "Date checker"
            name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
            try await view.wait(for: "name committed") { fixture.saved().draft?.items.first?.name == "Date checker" }
            let stepper = try #require(view.views(NSStepper.self).first)
            stepper.integerValue = 30
            let action = try #require(stepper.action)
            #expect(stepper.sendAction(action, to: stepper.target))
            try await view.wait(for: "saved name and timing selection") {
                let item = fixture.saved().draft?.items.first
                return item?.holdSeconds == 30 && item?.name == "Date checker"
            }
            try view.click(CGPoint(x: 690, y: 627)) // Save & Close
        }
        let restored = fixture.render()
        defer { restored.close() }
        try await restored.wait(for: "restored editor") { restored.briefEditor?.string == "Check the dates" }
        #expect(restored.views(NSTextField.self).contains { $0.stringValue == "Date checker" })
        #expect(restored.views(NSTextField.self).contains { $0.stringValue == "30" })
        #expect(await fixture.peer.requests.isEmpty)
    }

    @Test func projectAssignmentShowsCheckoutAndSendsExplicitChoices() async throws {
        let fixture = try await IntakeSheetFixture()
        defer { fixture.remove() }
        let item = TaskCreationItem(text: "Update labels", role: .implementer, projectID: "checkout",
                                    provider: "claude", model: "alternate")
        try await fixture.seed(item)
        let view = fixture.render()
        defer { view.close() }
        try await view.wait(for: "checkout and clean revision notice") {
            view.displayedText { $0.contains("latest commit") } != nil &&
                view.widgetElements().contains { $0.label == "Copy project path" }
        }
        #expect(view.displayedText { $0.contains("/example") } == nil)
        #expect(!view.widgetElements().contains { ($0.label + $0.value).contains("/example") })
        #expect(view.briefEditor?.string == item.text)
        #expect(view.views(NSStepper.self).isEmpty)
        try view.submitTasks()
        try await view.wait(for: "project submission") { fixture.host.snapshot?.cursor == 5 && view.briefEditor == nil }
        let requests = await fixture.peer.requests
        try #require(requests.count == 1)
        let request = try #require(try JSONSerialization.jsonObject(with: requests[0]) as? [String: Any])
        let values = try #require(request["items"] as? [[String: Any]])
        #expect(values.first?["id"] as? String == item.id)
        #expect(values.first?["project_id"] as? String == "checkout")
        #expect(values.first?["role"] as? String == "implementer")
        #expect(values.first?["provider"] as? String == "claude")
        #expect(values.first?["model"] as? String == "alternate")
    }

    @Test func mainTurnChangeRequiresExplicitReviewBeforeSending() async throws {
        let fixture = try await IntakeSheetFixture()
        defer { fixture.remove() }
        let view = fixture.render()
        defer { view.close() }
        try await view.typeBrief("Keep this assignment")
        try await view.wait(for: "original target") { fixture.saved().draft?.items.first?.text == "Keep this assignment" }
        await fixture.peer.advance()
        await fixture.host.refresh()
        try await view.wait(for: "review action below the editor") {
            guard let scroll = view.briefEditor?.enclosingScrollView?.superview?.enclosingScrollView else { return false }
            return scroll.frame.height < 327
        }
        try view.submitTasks()
        await Task.yield()
        #expect(await fixture.peer.requests.isEmpty)
        #expect(fixture.saved().draft?.target.turnID == nil)
        try view.click(CGPoint(x: 682, y: 563)) // Use Current Main Chat
        try await view.wait(for: "reviewed target") { fixture.saved().draft?.target.turnID == "next-turn" }
        try view.submitTasks()
        try await view.wait(for: "reviewed submission") { fixture.host.snapshot?.cursor == 5 && view.briefEditor == nil }
        let requests = await fixture.peer.requests
        try #require(requests.count == 1)
        let body = try #require(try JSONSerialization.jsonObject(with: requests[0]) as? [String: Any])
        #expect((body["target"] as? [String: Any])?["turn_id"] as? String == "next-turn")
    }

    @Test func duplicateAndAddPreserveIdentityAndRefuseIncompleteBatch() async throws {
        let fixture = try await IntakeSheetFixture()
        defer { fixture.remove() }
        let view = fixture.render()
        defer { view.close() }
        try await view.typeBrief("Review")
        try await view.wait(for: "first brief") { fixture.saved().draft?.items.first?.text == "Review" }
        try view.click(CGPoint(x: 680, y: 201)) // Duplicate
        try await view.wait(for: "named copy") { view.views(NSTextField.self).contains { $0.stringValue == "Review 2" } }
        try await view.wait(for: "saved copy") { fixture.saved().draft?.items.count == 2 }
        let pair = try #require(fixture.saved().draft?.items)
        #expect(Set(pair.map(\.id)).count == 2)
        try view.click(CGPoint(x: 798, y: 201)) // Add Task
        try await view.wait(for: "empty third slot") { view.briefEditor?.string == "" }
        try view.submitTasks()
        await Task.yield()
        #expect(await fixture.peer.requests.isEmpty)
        try await view.typeBrief("Check dates")
        try await view.wait(for: "completed third slot") { fixture.saved().draft?.items.last?.text == "Check dates" }
        let completed = try #require(fixture.saved().draft?.items)
        #expect(completed.count == 3)
        #expect(Array(completed.prefix(2)) == pair)
        try view.submitTasks()
        try await view.wait(for: "three-task review") { fixture.host.snapshot?.cursor == 5 && view.briefEditor == nil }
        let requests = await fixture.peer.requests
        try #require(requests.count == 1)
        let body = try #require(try JSONSerialization.jsonObject(with: requests[0]) as? [String: Any])
        let items = try #require(body["items"] as? [[String: Any]])
        #expect(items.compactMap { $0["id"] as? String } == completed.map(\.id))
    }

    @Test func timingLimitBlocksSubmissionUntilCorrected() async throws {
        let fixture = try await IntakeSheetFixture()
        defer { fixture.remove() }
        try await fixture.seed(TaskCreationItem(text: "Check tomorrow", holdSeconds: 86_401))
        let view = fixture.render()
        defer { view.close() }
        try await view.wait(for: "research controls") { !view.views(NSStepper.self).isEmpty }
        try view.submitTasks()
        await Task.yield()
        #expect(await fixture.peer.requests.isEmpty)
        let stepper = try #require(view.views(NSStepper.self).first)
        stepper.integerValue = 86_400
        let action = try #require(stepper.action)
        #expect(stepper.sendAction(action, to: stepper.target))
        try await view.wait(for: "valid hold") { fixture.saved().draft?.items.first?.holdSeconds == 86_400 }
        try view.submitTasks()
        try await view.wait(for: "corrected assignment") { fixture.host.snapshot?.cursor == 5 && view.briefEditor == nil }
        #expect(await fixture.peer.requests.count == 1)
    }

    @Test func lostReplyReopensForReceiptLookupOnly() async throws {
        let fixture = try await IntakeSheetFixture(loseReceipt: true)
        defer { fixture.remove() }
        do {
            let view = fixture.render()
            defer { view.close() }
            try await view.typeBrief("Send only once")
            try await view.wait(for: "saved intent") { fixture.saved().draft?.items.first?.text == "Send only once" }
            try view.submitTasks()
            try await view.wait(for: "uncertain delivery message") {
                view.displayedText { $0.contains("Nothing will be resent") } != nil
            }
            #expect(view.briefEditor == nil)
        }
        let pending = try #require(fixture.saved().pending.first)
        let restored = fixture.render()
        defer { restored.close() }
        try await restored.wait(for: "delivery review") { !restored.views(NSScrollView.self).isEmpty }
        try restored.click(CGPoint(x: 790, y: 627)) // Check Receipt
        try await restored.wait(for: "reconnected workspace") { fixture.host.isReady && fixture.host.snapshot?.cursor == 5 }
        try await restored.wait(for: "finished checking the receipt") {
            restored.views(NSProgressIndicator.self).isEmpty
        }
        await Task.yield()
        restored.window.displayIfNeeded()
        try restored.click(CGPoint(x: 824, y: 627)) // Done
        try await restored.wait(for: "reconciled pending request") { fixture.saved().pending.isEmpty }
        let requests = await fixture.peer.requests
        try #require(requests.count == 2)
        let original = try #require(try JSONSerialization.jsonObject(with: requests[0]) as? [String: Any])
        let inspection = try #require(try JSONSerialization.jsonObject(with: requests[1]) as? [String: Any])
        #expect(original["op"] as? String == "batch")
        #expect(inspection["op"] as? String == "inspect_batch")
        #expect(inspection["request_id"] as? String == pending.id)
        #expect(inspection["items"] as? NSArray == original["items"] as? NSArray)
    }
}

extension NativeSessionTests {
    @Test(arguments: [100, 120]) @MainActor
    func taskCreationStaysPresentedAcrossCursorGaps(zoom: Int) async throws {
        let fixture = try await IntakeSheetFixture()
        defer { fixture.remove() }
        try await fixture.seed(TaskCreationItem(text: "Keep this task"))
        let domain = "TaskCreation.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(zoom, forKey: MacPreference.workspaceZoom.rawValue)
        let workspace = Workspace(demo: false, host: fixture.host, welcomeDefaults: defaults)
        #expect(workspace.zoom.percent == zoom)
        workspace.showTasks()
        let sheet = OrbitSheet(workspace: workspace, viewport: CGSize(width: 1200, height: 800),
                               hasDraft: false, restoreStatusItem: { "" })
            .environment(workspace).environment(workspace.host).environment(workspace.store)
            .environmentObject(workspace.chat)
            .defaultAppStorage(defaults).environment(\.accessibilityEnabled, true)
        let view = HostedView(sheet, width: 1104, height: 736)
        defer { view.close() }
        view.window.setFrameOrigin(NSPoint(x: -12_000, y: -12_000))
        try await view.wait(for: "task sidebar") { !view.views(NSScrollView.self).isEmpty }
        // Click New Task only in this offscreen Tasks sheet.
        try await view.clickButton("New Task")
        try await view.wait(for: "task creation") { view.window.attachedSheet != nil }
        let intake = try #require(view.window.attachedSheet)
        intake.ignoresMouseEvents = true
        intake.alphaValue = 0
        func editor(_ root: NSView?) -> NSTextView? {
            guard let root else { return nil }
            if let text = root as? NSTextView, text.isEditable, !text.isFieldEditor { return text }
            return root.subviews.lazy.compactMap { editor($0) }.first
        }
        try await view.wait(for: "brief") { editor(intake.contentView)?.string == "Keep this task" }
        let original = try #require(editor(intake.contentView))
        func shortcut(done: Bool = false) throws {
            let input = done ? "\u{1b}" : "\r"
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: done ? [] : .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: intake.windowNumber, context: nil,
                characters: input, charactersIgnoringModifiers: input, isARepeat: false, keyCode: done ? 53 : 36))
            _ = intake.performKeyEquivalent(with: key)
        }

        await fixture.peer.holdRefresh(announce: true)
        try await view.wait(for: "draft refresh") { !fixture.host.isReady }
        view.window.displayIfNeeded()
        try shortcut()
        #expect(await fixture.peer.requests.isEmpty)
        #expect(view.window.attachedSheet === intake)
        #expect(editor(intake.contentView) === original)
        await fixture.peer.resumeRefresh()
        try await view.wait(for: "draft refresh complete") { fixture.host.isReady }
        try #require(view.window.attachedSheet === intake)
        try #require(editor(intake.contentView) === original)
        await fixture.peer.holdRefresh(announce: false)
        try shortcut()
        try await view.wait(for: "accepted batch awaiting snapshot") { !fixture.host.isReady }
        try shortcut()
        #expect(view.window.attachedSheet === intake)
        await fixture.peer.resumeRefresh()
        try await view.wait(for: "saved receipt") { fixture.host.isReady && editor(intake.contentView) == nil }
        let saved = try #require(fixture.saved().pending.first)
        #expect(saved.items.first?.text == "Keep this task")
        await fixture.peer.holdRefresh(announce: true)
        try await view.wait(for: "post-receipt refresh") { !fixture.host.isReady }
        view.window.displayIfNeeded()
        try #require(view.window.attachedSheet === intake)
        try shortcut()
        await fixture.peer.resumeRefresh()
        try await view.wait(for: "receipt still presented") { fixture.host.isReady && view.window.attachedSheet === intake }
        // Only Done on a confirmed receipt removes this pending request.
        // Closing a draft or an unconfirmed submission would leave it intact.
        try shortcut(done: true)
        try await view.wait(for: "receipt dismissed") { view.window.attachedSheet == nil }
        #expect(fixture.saved().pending.isEmpty)
        #expect(await fixture.peer.requests.count == 1)
    }
}
