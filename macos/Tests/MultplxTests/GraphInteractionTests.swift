import Metal
import SwiftUI
import Testing
import simd
@testable import Multplx

extension NativeSessionTests {
    @Test @MainActor func graphAnswerProtectsTheSameQuestionAcrossAgentSheets() async throws {
        let sample = PortfolioSnapshot.preview
        let question = try #require(sample.attention.first { $0.kind == .question })
        let model = GraphModel(sample)
        let assignee = GraphAgentSelection(node: try #require(model.byID[question.taskKey]))
        let parentID = try #require(assignee.node.parentID)
        let parent = GraphAgentSelection(node: try #require(model.byID[parentID]))
        let submissions = GraphAnswerSubmissions()
        let key = GraphQuestionIdentity(question)
        assignee.answers[key] = "   Original answer   "
        parent.answers[key] = "Other draft"
        try await submissions.submit(question, from: assignee) { _, answer in
            #expect(answer == "Original answer")
            #expect(submissions.status[key] == .sending)
            try await submissions.submit(question, from: parent) { _, _ in
                Issue.record("The parent sheet submitted an in-flight question twice")
            }
            assignee.answers[key] = "Newer answer"
        }
        #expect(submissions.status[key] == .submitted)
        #expect(assignee.answers[key] == "Newer answer")
        #expect(parent.answers[key] == "Other draft")
        try await submissions.submit(question, from: assignee) { _, _ in
            Issue.record("A completed question was submitted again")
        }
    }

    @Test @MainActor func graphInlineAnswerRetainsRejectedDraftAndReplacesItOnSuccess() async throws {
        let sample = PortfolioSnapshot.preview
        let question = try #require(sample.attention.first { $0.kind == .question })
        var answers: [String] = []
        let state = GraphAgentSelection(node: try #require(GraphModel(sample).byID[question.taskKey]))
        let key = GraphQuestionIdentity(question)
        let submissions = GraphAnswerSubmissions()
        let view = HostedView(ScrollView {
            GraphInlineAnswer(item: question, isReadOnly: false, selection: state, submissions: submissions) { item, text in
                #expect(item.id == question.id)
                answers.append(text)
                if answers.count == 1 { throw WorkspaceFailure("Fixture unavailable") }
            }.padding(18)
        }, width: 308, height: 600)
        defer { view.close() }
        func editor() -> NSTextView? { view.views(NSTextView.self).first { $0.isEditable } }
        try await view.wait(for: "inline editor") { editor() != nil }
        let field = try #require(editor())
        let draft = "   Use the smaller change.   "
        field.insertText(draft, replacementRange: NSRange(location: 0, length: 0))
        let pane = try #require(field.enclosingScrollView?.superview?.enclosingScrollView?.documentView)
        func send(shift: CGFloat) throws {
            let area = field.convert(field.bounds, to: view.host)
            let edge = pane.convert(pane.bounds, to: view.host).maxX
            try view.click(CGPoint(x: edge - 78, y: area.maxY + 27 + shift))
        }
        try await Task.sleep(for: .milliseconds(60))
        view.host.layoutSubtreeIfNeeded()
        let initialHeight = pane.frame.height
        let initialPosition = field.convert(field.bounds, to: pane).minY
        try send(shift: 0)
        // Scrollbars can also reflow the question above the editor. Only the
        // extra height below the draft belongs to the provider rejection.
        func errorHeight() -> CGFloat {
            pane.frame.height - initialHeight - (field.convert(field.bounds, to: pane).minY - initialPosition)
        }
        try await view.wait(for: "rejected answer") {
            answers.count == 1 && editor() != nil && errorHeight() > 0
        }
        #expect(field.string == draft)
        #expect(state.answers[key] == draft)
        try send(shift: errorHeight())
        try await view.wait(for: "submitted question") {
            answers.count == 2 && !view.views(NSTextView.self).contains { $0 === field }
        }
        #expect(answers == ["Use the smaller change.", "Use the smaller change."])
        #expect(state.answers[key] == nil)
    }

    @Test @MainActor func graphBranchFoldingKeepsItsAnchorAndRestoresDisclosureControls() async throws {
        let view = HostedView(AgentGraphView(snapshot: .preview, isReadOnly: true, isStale: true,
                                             onMessage: { _, _, _ in Issue.record("Read-only message") },
                                             onAnswer: { _, _ in Issue.record("Read-only answer") }))
        defer { view.close() }
        func disclosures() -> [NSButton] {
            view.views(NSButton.self).filter { $0.accessibilityIdentifier().hasPrefix("agent-branch-") }
        }
        try await view.wait(for: "preview branches") { disclosures().count > 1 }
        let initial = Set(disclosures().map { $0.accessibilityIdentifier() })
        func root() -> NSButton? { disclosures().first { $0.accessibilityIdentifier() == "agent-branch-" + GraphModel.rootID } }
        let button = try #require(root())
        let anchor = button.convert(button.bounds, to: view.host)
        let fold = try #require(button.action)
        // Avoid starting a nested AppKit tracking loop in Swift Testing.
        #expect(button.sendAction(fold, to: button.target))
        try await view.wait(for: "collapsed branch") { disclosures().count == 1 }
        let collapsed = try #require(root())
        #expect(collapsed.accessibilityLabel()?.hasPrefix("Expand branch") == true)
        let current = collapsed.convert(collapsed.bounds, to: view.host)
        #expect(abs(current.midX - anchor.midX) < 1)
        #expect(abs(current.midY - anchor.midY) < 1)
        let expand = try #require(collapsed.action)
        #expect(collapsed.sendAction(expand, to: collapsed.target))
        try await view.wait(for: "restored graph") { Set(disclosures().map { $0.accessibilityIdentifier() }) == initial }
        #expect(root()?.accessibilityLabel()?.hasPrefix("Collapse branch") == true)
    }

    @Test @MainActor func graphOrbitKeysNavigateTheVisibleTreeAndRestoreTheCamera() throws {
        _ = NSApplication.shared
        let model = GraphModel(.preview)
        let layout = GraphLayout(rootID: GraphModel.rootID, branches: model.nodes.map(\.branch))
        let cards = try layout.placements.map { placement in
            GraphCardContent(try #require(model.byID[placement.id]), placement: placement)
        }
        let surface = GraphOrbitSurface(frame: CGRect(x: 0, y: 0, width: 980, height: 640))
        defer { surface.suspend() }
        var selections: [String?] = []
        surface.onSelect = { selections.append($0) }
        func select(_ index: Int) {
            surface.update(layout: layout, cards: cards, dark: false, selectedID: layout.placements[index].id, focus: nil)
        }
        func key(_ code: UInt16, flags: NSEvent.ModifierFlags = []) throws {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code
            ))
            surface.keyDown(with: event)
        }
        select(0)
        if MTLCreateSystemDefaultDevice() == nil {
            // Headless runners keep Flat active and must ignore Orbit input.
            #expect(surface.renderer == nil)
            try key(125)
            #expect(selections.isEmpty)
            return
        }
        let tree = try #require(surface.tree)
        let child = try #require(tree.parents.firstIndex(of: 0))
        try key(125) // Down into the first child
        #expect(selections == [tree.ids[child]])
        #expect(length(surface.projected(tree.positions[child]) - surface.center) < 0.01)
        select(child)
        try key(126) // Up to parent
        try key(124) // Next
        try key(123) // Previous
        try key(53)  // Escape
        #expect(selections == [tree.ids[child], tree.ids[0], tree.ids[child + 1], tree.ids[child - 1], nil])
        surface.zoom(100)
        #expect(surface.scale == 3)
        surface.zoom(0.0001)
        #expect(surface.scale == surface.fitScale * 0.33)
        try key(36)
        #expect(length(surface.projected(tree.positions[child]) - surface.center) < 0.01)
        surface.orbit(surface.center, surface.center + SIMD2(120, 160), 0.05)
        #expect(length(surface.velocity) > 0)
        try key(15) // R resets rotation, motion and scale
        #expect(surface.velocity == .zero)
        #expect(surface.scale == surface.fitScale)
    }

    @Test @MainActor func graphComposeClickDistinguishesNewTasksFromWorkerMessages() async throws {
        let workspace = Workspace(demo: true)
        let sample = try #require(workspace.store.snapshot)
        let task = try #require(sample.active.first)
        for mode in [GraphComposeMode.task, .message] {
            let recipient: ChatRecipient = mode == .task ? .orchestrator : .managedTask(task)
            let request = GraphComposeRequest(mode: mode, recipient: recipient,
                                              title: mode == .task ? "Orchestrator" : task.title, symbol: "")
            var deliveries: [String] = []
            let sheet = GraphComposeSheet(request: request, workspaceHome: sample.home) { text, actual, files in
                #expect(files.isEmpty)
                switch actual {
                case .orchestrator: #expect(mode == .task)
                case .managedTask(let selected):
                    #expect(mode == .message)
                    #expect(selected.id == task.id)
                }
                deliveries.append(text)
            }
            let view = HostedView(sheet.environmentObject(workspace.chat).environment(workspace.store),
                                  width: 640, height: 540)
            defer { view.close() }
            func composer() -> NSTextView? {
                view.views(NSTextView.self).first { $0.accessibilityIdentifier() == "graph-composer" }
            }
            try await view.wait(for: "graph composer") { composer()?.isEditable == true }
            let editor = try #require(composer())
            let draft = "Check the release checklist."
            editor.insertText(draft, replacementRange: NSRange(location: 0, length: 0))
            try await Task.sleep(for: .milliseconds(60))
            view.host.layoutSubtreeIfNeeded()
            let bounds = editor.convert(editor.bounds, to: view.host)
            try view.click(CGPoint(x: bounds.maxX - 46, y: bounds.maxY + 38))
            try await view.wait(for: "graph delivery") { !deliveries.isEmpty && editor.string.isEmpty }
            #expect(deliveries == [mode == .task ? "Please start a new task for this request.\n\n" + draft : draft])
        }
    }

    @Test @MainActor func workspaceNoticeRoutesResetFiltersWithoutLosingAgentDraftOrEnablingDemoWrites() async throws {
        let workspace = Workspace(demo: true)
        let snapshot = try #require(workspace.store.snapshot)
        let active = try #require(snapshot.active.first)
        let archived = try #require(snapshot.tasks.first { $0.isHistory })
        let question = try #require(snapshot.attention.first { $0.kind == .question })
        let target = WorkerChatTarget(task: active, statePath: snapshot.statePath)
        let selected = workspace.chatSelection.select(target)
        #expect(selected)
        workspace.chatSelection.hasWorkerDraft = true
        workspace.filter = TaskFilter(project: "unrelated", search: "nonmatching")
        workspace.openNotice(task: archived.id)
        #expect(workspace.history)
        #expect(workspace.filter == TaskFilter())
        #expect(workspace.tab == .tasks && workspace.selected == archived.id)
        workspace.openNotice(task: active.id)
        #expect(!workspace.history)
        #expect(workspace.selected == active.id)
        workspace.openNotice(task: nil)
        #expect(workspace.tab == .chat)
        #expect(workspace.chatSelection.selectedWorker == nil)
        #expect(workspace.chatSelection.worker?.id == target.id)
        #expect(workspace.chatSelection.hasWorkerDraft)
        workspace.resumeConversation(in: .codex)
        #expect(workspace.sheet?.id == "conversations-codex")
        await #expect(throws: WorkspaceFailure.self) {
            try await workspace.send("Stay in sample", to: .managedTask(active), attachments: [])
        }
        await #expect(throws: WorkspaceFailure.self) {
            try await workspace.answer(question, "Never deliver a demo answer.")
        }
    }

    @Test @MainActor func graphOrbitPointerGesturesPreserveFocusAndStopWhenDisabled() async throws {
        let model = GraphModel(.preview)
        let layout = GraphLayout(rootID: GraphModel.rootID, branches: model.nodes.map(\.branch))
        let controls = GraphOrbitControls()
        let selected = try #require(layout.placements.last?.id)
        var fallback = false
        var selections: [String?] = []
        let orbit = GraphOrbitView(
            controls: controls, layout: layout, nodes: model.byID, selectedID: selected,
            focus: GraphFocusRequest(nodeID: selected, sequence: 1),
            onSelect: { selections.append($0) }, unavailable: { fallback = true }
        )
        let view = HostedView(orbit.disabled(false), width: 820, height: 540)
        defer { view.close() }
        try await view.wait(for: "Orbit renderer or Flat fallback") {
            fallback || (controls.surface?.renderer != nil && controls.surface?.tree != nil)
        }
        let surface = try #require(controls.surface)
        guard MTLCreateSystemDefaultDevice() != nil else {
            #expect(fallback && surface.renderer == nil)
            return
        }
        let tree = try #require(surface.tree)
        let index = try #require(tree.ids.firstIndex(of: selected))
        try await view.wait(for: "focused zoom") { controls.percent == 145 }
        #expect(length(surface.projected(tree.positions[index]) - surface.center) < 0.01)

        func event(_ type: NSEvent.EventType, _ point: CGPoint, _ time: Double,
                   flags: NSEvent.ModifierFlags = [], count: Int = 1) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: surface.convert(point, to: nil), modifierFlags: flags, timestamp: time,
                windowNumber: view.window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1
            ))
        }
        let start = CGPoint(x: 220, y: 180)
        let end = CGPoint(x: 268, y: 205)
        func drag(_ flags: NSEvent.ModifierFlags) throws {
            let down = try event(.leftMouseDown, start, 1, flags: flags)
            let move = try event(.leftMouseDragged, end, 1.1, flags: flags)
            let up = try event(.leftMouseUp, end, 1.3, flags: flags)
            surface.mouseDown(with: down)
            surface.mouseDragged(with: move)
            surface.mouseUp(with: up)
        }
        let pan = surface.pan
        let rotation = surface.rotation
        try drag(.shift)
        #expect(surface.pan == pan + SIMD2(48, -25))
        #expect(surface.rotation == rotation)
        try drag(.option)
        #expect(surface.rotation != rotation)
        #expect(surface.velocity.x == 0 && surface.velocity.y == 0 && surface.velocity.z != 0)
        try drag([])
        #expect(surface.velocity.x != 0 || surface.velocity.y != 0)
        #expect(selections.isEmpty)
        let outside = CGPoint(x: 3, y: 3)
        surface.mouseDown(with: try event(.leftMouseDown, outside, 2, count: 2))
        surface.mouseUp(with: try event(.leftMouseUp, outside, 2.1, count: 2))
        #expect(selections == [nil])
        #expect(surface.scale == surface.fitScale)
        view.host.rootView = orbit.disabled(true)
        try await view.wait(for: "suspended Orbit") {
            view.host.layoutSubtreeIfNeeded()
            return surface.renderer == nil
        }
        #expect(surface.velocity == .zero && surface.link == nil)
    }

    @Test @MainActor func graphViewportSeparatesHistoryClicksFromSelectionAndCentersTheRequestedNode() async throws {
        let model = GraphModel(.preview)
        let active = try #require(model.nodes.first { !$0.isRoot && !$0.isHistorical })
        let archived = try #require(model.nodes.first { $0.isHistorical })
        let root = GraphModel.rootID
        let layout = GraphLayout(rootID: root, branches: [
            .init(id: root, parentID: nil, isHistorical: false),
            .init(id: active.id, parentID: root, isHistorical: false),
            .init(id: archived.id, parentID: root, isHistorical: true)
        ])
        var selections: [String?] = []
        var requestedHistory: [String] = []
        func viewport(_ focus: GraphFocusRequest? = nil) -> GraphViewport {
            GraphViewport(spatial: .constant(false), layout: layout, nodes: model.byID, selectedID: nil, focus: focus,
                          footnote: nil, revealedHistory: [], onSelect: { selections.append($0) },
                          onSetBranchCollapsed: { _, _ in Issue.record("Unrequested branch toggle"); return false },
                          onRevealHistory: { requestedHistory.append($0) })
        }
        let view = HostedView(viewport(), width: 900, height: 640)
        defer { view.close() }
        func disclosure() -> CGRect? {
            let button = view.views(NSButton.self).first { $0.accessibilityIdentifier() == "agent-branch-" + root }
            return button.map { $0.convert($0.bounds, to: view.host) }
        }
        let size = view.host.bounds.size
        let camera = GraphCamera.fit(layout.bounds, in: size)
        let frame = try #require(layout[root]?.frame)
        let card = camera.viewportPoint(frame.origin)
        try await view.wait(for: "fitted root") {
            guard let rect = disclosure() else { return false }
            return abs(rect.minY - card.y) < 2
        }
        try view.click(camera.viewportPoint(CGPoint(x: frame.maxX - 36, y: frame.maxY - 19)))
        try await view.wait(for: "history disclosure") { requestedHistory == [root] }
        #expect(selections.isEmpty)
        try view.click(camera.viewportPoint(CGPoint(x: frame.midX, y: frame.midY)))
        try await view.wait(for: "selected root") { selections == [root] }

        view.host.rootView = viewport(GraphFocusRequest(nodeID: active.id, sequence: 1))
        let child = try #require(layout[active.id]?.frame)
        let expected = size.height / 2 - (child.midY - frame.minY)
        try await view.wait(for: "recentered hierarchy") {
            guard let rect = disclosure() else { return false }
            return abs(rect.minY - expected) < 2
        }
        try view.click(CGPoint(x: size.width / 2, y: size.height / 2))
        try await view.wait(for: "focused agent at center") { selections == [root, active.id] }
    }
}
