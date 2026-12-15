import SwiftUI
import Testing
@testable import Multplx

private actor IntakeSurfacePeer: NativeHostTransport {
    var turn: String?
    var requests: [Data] = []
    var cursor: UInt64 = 4
    let loseReceipt: Bool

    init(loseReceipt: Bool) { self.loseReceipt = loseReceipt }
    func advance() { turn = "next-turn" }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let fields = try #require(try JSONSerialization.jsonObject(with: request) as? [String: Any])
        switch fields["op"] as? String {
        case "hello", "snapshot":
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
        cursor = 5
        return Data(#"{"v":1,"id":"\#(id)","type":"receipt","cursor":5,"status":"saved","message":"Saved"}"#.utf8)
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

    func seed(_ item: TaskCreationItem) throws {
        let model = saved()
        var batch = try #require(model.draft)
        batch.items = [item]
        model.edit(batch)
        try #require(model.storageProblem == nil)
    }

    func render() -> HostedView<some View> {
        HostedView(TaskCreationSheet().environment(host).frame(width: 1080, height: 760), width: 1080, height: 760)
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
        try fixture.seed(item)
        let view = fixture.render()
        defer { view.close() }
        try await view.wait(for: "checkout and clean revision notice") {
            view.displayedText { $0.contains("/example") && $0.contains("latest commit") } != nil
        }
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
        try fixture.seed(TaskCreationItem(text: "Check tomorrow", holdSeconds: 86_401))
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
