import Metal
import SwiftUI
import Testing
@testable import Multplx

private func agentSnapshot(_ fixture: ChatProviderFixture, provider: ChatHarness = .codex, generation: Int = 1,
                           primary: ChatHarness = .codex) throws -> PortfolioSnapshot {
    let home = fixture.home.path
    return try PortfolioSnapshot.decode(Data("""
    {"snapshot":{"mx_home":"\(home)","roots":{"state":"\(home)/state"},
      "primary":{"schema":"mx-primary-observation.v1","home":"\(home)","state":"\(home)/state",
                 "status":"live","provider":"\(primary.rawValue)","identity_verified":true},
      "portfolio":{"schema":"mx-portfolio.v1","tasks":[
        {"key":"\(home)#task:checkout","id":"checkout","role":"coordinator","title":"Checkout coordinator",
         "freshness":{"status":"fresh"},"observation":{"quality":"current","state":"running"},
         "project":{"id":"shop","display_name":"Storefront","path":"/fixture/Apps/Storefront #7"},"harness":"codex","state":"running",
         "owner":{"home":"\(home)","state":"\(home)/state"},"brief":{"revision":1},
         "description":"Coordinate checkout validation and review the launch checklist.",
         "attempt":{"id":"coordinator","generation":1},
         "sessions":[{"provider":"tmux","endpoint":"%41","current":true,"attempt_id":"coordinator"}]},
        {"key":"\(home)/nested#task:review","id":"review","role":"reviewer","title":"Review checkout changes",
         "freshness":{"status":"fresh"},"observation":{"quality":"current","state":"running"},
         "project":{"id":"shop","display_name":"Storefront","path":"/fixture/Apps/Storefront #7"},"harness":"\(provider.rawValue)","state":"running",
         "description":"Check that the new invoice payment option preserves the existing approval rules.",
         "owner":{"home":"\(home)/nested","state":"\(home)/nested/state","parent_id":"checkout","parent_home":"\(home)"},
         "brief":{"revision":2,"path":"/sample/brief.md"},"attempt":{"id":"review-session","generation":\(generation)},
         "sessions":[{"provider":"tmux","endpoint":"%42","current":true,"attempt_id":"review-session"}]}
      ],"native_children":{"records":[{"key":"native","parent_task_key":"\(home)/nested#task:review",
         "child_id":"native-child","provider":"codex","current_attempt":true,"state":"started"}]}}},
      "artifacts":[{"label":"Accepted brief","source_path":"/sample/brief.md","url":"/artifact/data/brief.md"}]}
    """.utf8))
}

private func agentReceipt(_ fixture: ChatProviderFixture, task: PortfolioTask,
                          session: String = ChatProviderFixture.thread, endpoint: String? = nil) throws -> ChatRuntime.WorkerReceipt {
    let route = try #require(task.chatRoute)
    let binding: ChatObject = ["task_id": route.task, "owner_state": route.ownerState, "backend": route.backend,
                               "session_id": session, "transcript_path": fixture.rollout.path, "endpoint": endpoint ?? route.endpoint,
                               "provider": task.harness?.rawValue ?? "codex", "leaf_id": "reply",
                               "attempt": ["id": route.attempt, "generation": route.generation, "brief_revision": route.revision]]
    let data = try JSONSerialization.data(withJSONObject: ["provider_session": binding, "transcript_available": true,
                                                            "binding": "current-task-attempt"])
    try data.write(to: fixture.root.appendingPathComponent("worker-receipt.json"))
    return try JSONDecoder().decode(ChatRuntime.WorkerReceipt.self, from: data)
}

private func writeAgentHistory(_ fixture: ChatProviderFixture, provider: ChatHarness) throws {
    let session = ChatProviderFixture.thread
    let lines: [String]
    switch provider {
    case .codex:
        lines = [
            #"{"type":"session_meta","payload":{"id":"\#(session)"}}"#,
            #"{"type":"turn_context","payload":{"model":"fixture-review","effort":"high"}}"#,
            #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn"}}"#,
            #"{"type":"response_item","payload":{"id":"request","type":"message","role":"user","content":[{"type":"input_text","text":"Is the invoice payment change ready?"}]}}"#,
            #"{"type":"response_item","payload":{"id":"tool","type":"function_call","call_id":"suite","name":"exec_command","arguments":"{\"cmd\":\"swift test --filter InvoiceTests\"}"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"suite","output":"All 18 tests passed."}}"#,
            #"{"type":"response_item","payload":{"id":"reply","type":"message","role":"assistant","content":[{"type":"output_text","text":"The checkout tests pass. The approval rule still applies to invoices above the configured limit.\n\nI also checked the boundary cases. The form keeps the invoice number when the customer changes payment methods."}]}}"#,
            #"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn","duration_ms":18000}}"#,
            #"{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":8400},"model_context_window":128000}}}"#
        ]
    case .claude:
        lines = [
            #"{"type":"assistant","sessionId":"other","uuid":"wrong","message":{"role":"assistant","content":"Different session"}}"#,
            #"{"type":"assistant","sessionId":"\#(session)","uuid":"reply","message":{"role":"assistant","usage":{"input_tokens":210,"output_tokens":92},"content":"The checkout tests pass."}}"#
        ]
    case .pi:
        lines = [
            #"{"type":"session","id":"\#(session)"}"#,
            #"{"type":"message","id":"other","message":{"role":"assistant","content":"Different branch"}}"#,
            #"{"type":"message","id":"reply","message":{"role":"assistant","usage":{"totalTokens":501,"input":302,"output":111},"content":"The checkout tests pass."}}"#
        ]
    case .cursor:
        lines = [
            #"{"type":"response","sessionID":"other","turn":"test","text":"Different session"}"#,
            #"{"type":"response","sessionID":"\#(session)","turn":"test","text":"The checkout tests pass."}"#
        ]
    }
    try FileManager.default.createDirectory(at: fixture.rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: fixture.rollout)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.rollout.path)
}

@Test func agentModalFollowsWindowAndScopesNestedAssignments() throws {
    let fixture = try ChatProviderFixture()
    let graph = GraphModel(try agentSnapshot(fixture))
    let root = try #require(graph.nodes.first)
    let coordinator = try #require(graph.nodes.first { $0.role == "Coordinator" })
    let worker = try #require(graph.nodes.first { $0.role == "Reviewer" })
    let native = try #require(graph.byID["native"])
    #expect(graph.assignments(for: root).map(\.taskID) == ["checkout"])
    #expect(graph.assignments(for: coordinator).map(\.taskID) == ["checkout", "review"])
    #expect(graph.assignments(for: worker).map(\.taskID) == ["review"])
    #expect(graph.assignments(for: native).isEmpty)
    #expect(graph.taskContext(for: root) == nil)
    for node in [coordinator, worker, native] {
        #expect(graph.taskContext(for: node)?.project.path == "/fixture/Apps/Storefront #7")
    }
    #expect(graph.taskContext(for: native)?.ownerHome == fixture.home.path + "/nested")
    #expect(native.chatRecipient == nil)
    #expect(worker.task?.artifacts.first?.title == "Accepted brief")
    let original = GraphAgentSelection(node: worker)
    let newer = GraphModel(try agentSnapshot(fixture, generation: 2))
    #expect(original.matches(worker))
    #expect(!original.matches(newer.byID[worker.id]))
    #expect(!original.matches(nil))
    for size in [CGSize(width: 500, height: 360), CGSize(width: 850, height: 540),
                 CGSize(width: 1240, height: 800), CGSize(width: 3440, height: 1440)] {
        for zoom in [0.8, 1.0, 1.3] {
            let logical = CGSize(width: size.width / zoom, height: size.height / zoom)
            let panel = GraphAgentSelection.size(in: logical)
            #expect(panel.width * zoom < size.width && panel.height * zoom < size.height)
            #expect(panel.width >= logical.width * 0.7 - 1 && panel.height >= logical.height * 0.7 - 1)
        }
    }
}

extension NativeSessionTests {
    @Test @MainActor func agentModalCopiesTheExactWorkspacePathIntoAnIsolatedPasteboard() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let original = "/private/tmp/Long workspace Café #7/日本語/with spaces/"
        let view = HostedView(WorkspacePathButton(path: original, pasteboard: board), width: 44, height: 44)
        defer { view.close() }
        try await Task.sleep(for: .milliseconds(100))
        try view.click(CGPoint(x: 22, y: 22))
        try await view.wait(for: "path copied") { board.string(forType: .string) == original }
    }

    @Test(arguments: ChatHarness.allCases)
    @MainActor func agentModalVerifiesAllProviderReceiptsAndRejectsSessionChanges(provider: ChatHarness) async throws {
        let fixture = try ChatProviderFixture()
        let graph = GraphModel(try agentSnapshot(fixture, provider: provider))
        var environment = fixture.environment
        environment["MX_TEST_COMPOSER_VIZ"] = "1"
        let controller = ChatController(environment: environment)
        controller.configure(home: fixture.home)
        defer { controller.configure(home: nil) }
        let worker = try #require(graph.nodes.first { $0.role == "Reviewer" })
        let task = try #require(worker.task)
        let selection = GraphAgentSelection(node: worker)
        try writeAgentHistory(fixture, provider: provider)
        let receipt = try agentReceipt(fixture, task: task)
        let conversation = AgentConversation()
        let source = try receipt.source(for: task)
        try await conversation.read(source, for: selection)
        #expect(conversation.messages.last?.text.hasPrefix("The checkout tests pass.") == true)
        #expect(!conversation.messages.contains { $0.text.contains("Different") })
        switch provider {
        case .claude:
            #expect(conversation.usage?.input == 210 && conversation.usage?.output == 92)
            #expect(conversation.usage?.total == nil)
        case .pi:
            #expect(conversation.usage?.input == 302 && conversation.usage?.output == 111)
            #expect(conversation.usage?.total == 501)
        case .cursor, .codex:
            #expect(conversation.usage == nil)
        }
        let route = try #require(task.chatRoute)
        let target = WorkerChatTarget(task: task, statePath: nil).worker
        let read = try await controller.workerConversation(target, route: route)
        #expect(read.messages == conversation.messages)
        try await controller.send("Check again", attachments: [], to: route, home: fixture.home)
        let payload = try #require(fixture.calls("workspace-send").first?["payload"] as? ChatObject)
        #expect((payload["route"] as? ChatObject)?["owner_state"] as? String == task.ownerState)
        if provider == .codex {
            let start = #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"next"}}"#
            let line = #"{"type":"response_item","payload":{"id":"extra","type":"message","role":"assistant","content":[{"type":"output_text","text":"Live update"}]}}"#
            let append = try FileHandle(forWritingTo: fixture.rollout)
            try append.seekToEnd()
            try append.write(contentsOf: Data((start + "\n" + line + "\n").utf8))
            try append.close()
            #expect(try await chatEventually { conversation.working && conversation.messages.last?.text == "Live update" })
        }
        let newer = GraphModel(try agentSnapshot(fixture, provider: provider, generation: 2))
        let newerTask = try #require(newer.byID[worker.id]?.task)
        #expect(throws: WorkspaceFailure.self) { try receipt.source(for: newerTask) }
        let wrongPane = try agentReceipt(fixture, task: task, endpoint: "%999")
        #expect(throws: WorkspaceFailure.self) { try wrongPane.source(for: task) }
        let changed = try agentReceipt(fixture, task: task, session: ChatProviderFixture.olderThread).source(for: task)
        await #expect(throws: WorkspaceFailure.self) { try await conversation.read(changed, for: selection) }
        #expect(conversation.changed)
        #expect(selection.session == ChatProviderFixture.thread)
    }

    @Test @MainActor func agentModalCannotRedirectConsoleDraftOrStartAnotherSession() async throws {
        let fixture = try ChatProviderFixture()
        try fixture.mark("live")
        try fixture.mark("console-provider")
        let controller = ChatController(environment: fixture.environment)
        controller.configure(home: fixture.home)
        defer { controller.configure(home: nil) }
        try #require(await chatEventually { controller.primaryProvider == .claude })
        let destination = try #require(controller.agentConsoleDestination)
        await #expect(throws: (any Error).self) { try await controller.agentConsoleCommand(for: destination) }
        controller.configure(home: nil)
        await #expect(throws: WorkspaceFailure.self) { try await controller.agentConsoleCommand(for: destination) }
        #expect(fixture.calls("launch").isEmpty)
        #expect(fixture.calls("new-session").isEmpty)
        #expect(fixture.calls("send-keys").isEmpty)
    }

    @Test @MainActor func agentModalDeduplicatesRepeatedEchoesIncludingConcurrentReplies() async throws {
        let conversation = AgentConversation()
        let request = ChatMessage(id: "1", role: .user, text: "Review")
        conversation.receive([request], telemetry: .init())
        for _ in 1...2 { try await conversation.submit("Review", attachments: []) {} }
        #expect(conversation.outgoing.count == 2)
        conversation.receive([request, request], telemetry: .init())
        #expect(conversation.outgoing.count == 1)
        conversation.receive([request, request, request], telemetry: .init())
        #expect(conversation.outgoing.isEmpty)
        try await conversation.submit("Review", attachments: []) {
            conversation.receive([request, request, request, request], telemetry: .init())
        }
        #expect(conversation.outgoing.isEmpty)
    }
}

extension NativeSessionTests {
    @Test @MainActor func agentModalCopiesExactProjectAndWorkspaceToSeparateActions() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let fixture = try ChatProviderFixture()
        try await fixture.bind(webSocket: true)
        let snapshot = try agentSnapshot(fixture)
        let model = GraphModel(snapshot)
        let worker = GraphAgentSelection(node: try #require(model.nodes.first { $0.role == "Reviewer" }))
        let task = try #require(worker.node.task)
        try writeAgentHistory(fixture, provider: .codex)
        _ = try agentReceipt(fixture, task: task)
        let controller = ChatController(environment: fixture.environment)
        let store = PortfolioStore(preview: true)
        controller.configure(home: fixture.home)
        defer { controller.configure(home: nil) }
        try #require(await chatEventually { controller.status == .ready })
        let panel = AgentModal(selection: worker, current: worker.node, model: model, snapshot: snapshot,
                               readOnly: false, stale: false, submissions: GraphAnswerSubmissions(), send: { _, _, _ in },
                               answer: { _, _ in }, focus: {}, openTask: { _ in }, pathPasteboard: board)
            .environmentObject(controller).environment(store)
        let view = HostedView(panel, width: 868, height: 560)
        defer { view.close() }
        try await view.wait(for: "worker transcript") { worker.session != nil && !view.views(NSTextView.self).isEmpty }
        try view.click(CGPoint(x: 710, y: 31))
        try await view.wait(for: "details") { view.views(NSTextView.self).allSatisfy { !$0.isEditable } }
        try await Task.sleep(for: .milliseconds(200))
        try view.click(CGPoint(x: 266, y: 425))
        try await view.wait(for: "project folder copied") {
            board.string(forType: .string) == "/fixture/Apps/Storefront #7"
        }
        try view.click(CGPoint(x: 200, y: 535))
        try await view.wait(for: "workspace copied") {
            board.string(forType: .string) == fixture.home.path + "/nested"
        }
        try await fixture.stopOwner()
    }

    @Test @MainActor func agentModalClicksDeliverToOriginalSessionAndRestoreUnsentContent() async throws {
        let fixture = try ChatProviderFixture()
        try await fixture.bind(webSocket: true)
        let snapshot = try agentSnapshot(fixture)
        let model = GraphModel(snapshot)
        let root = GraphAgentSelection(node: try #require(model.byID[GraphModel.rootID]))
        let worker = GraphAgentSelection(node: try #require(model.nodes.first { $0.role == "Reviewer" }))
        let task = try #require(worker.node.task)
        try writeAgentHistory(fixture, provider: .codex)
        _ = try agentReceipt(fixture, task: task)
        let environment = fixture.environment.merging(["MX_TEST_COMPOSER_VIZ": "1"]) { _, value in value }
        let controller = ChatController(environment: environment)
        let store = PortfolioStore(preview: true)
        controller.configure(home: fixture.home)
        defer { controller.configure(home: nil) }
        try #require(await chatEventually { controller.status == .ready })
        let storage = ChatAttachmentStore(directory: fixture.root.appendingPathComponent("Agent Attachments"))
        var attachmentPayload: String?
        func panel(_ selection: GraphAgentSelection) -> some View {
            AgentModal(selection: selection, current: model.byID[selection.node.id], model: model,
                       snapshot: snapshot, readOnly: false, stale: false, submissions: GraphAnswerSubmissions(),
                       send: { text, recipient, files in
                switch recipient {
                case .orchestrator:
                    try await controller.send(text, attachments: files)
                case .managedTask(let task):
                    let route = try #require(task.chatRoute)
                    let rendered = try ChatInput(text, attachments: files, store: storage).renderedText(nativeImages: false)
                    attachmentPayload = rendered
                    try await controller.send(rendered, attachments: [], to: route, home: fixture.home)
                }
            }, answer: { _, _ in Issue.record("Unexpected answer") }, focus: {}, openTask: { _ in })
            .environmentObject(controller).environment(store).id(selection.id)
        }
        let view = HostedView(panel(root), width: 868, height: 560)
        defer { view.close() }
        func editor() -> NSTextView? {
            view.views(NSTextView.self).first { $0.accessibilityIdentifier() == "graph-composer" && $0.isEditable }
        }
        func enter(_ text: String, into input: NSTextView) {
            input.insertText(text, replacementRange: NSRange(location: 0, length: input.string.utf16.count))
        }
        func clickSend(_ field: NSTextView) async throws {
            try await Task.sleep(for: .milliseconds(70))
            view.host.layoutSubtreeIfNeeded()
            let frame = field.convert(field.bounds, to: view.host)
            try view.click(CGPoint(x: frame.maxX + 23, y: frame.minY + 17))
        }
        try await view.wait(for: "root editor") { editor() != nil }
        let initial = try #require(editor())
        enter("rejected", into: initial)
        try await clickSend(initial)
        try await view.wait(for: "rejected root send") {
            fixture.calls("turn/start").count == 1 && !controller.sendingMessage && initial.isEditable
        }
        #expect(initial.string == "rejected" && root.draft.hasContent)
        view.host.rootView = panel(worker)
        try await view.wait(for: "agent transcript") { editor() != nil && worker.session != nil }
        let agent = try #require(editor())
        #expect(agent.string.isEmpty)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let file = fixture.root.appendingPathComponent("invoice.txt")
        let contents = Data("Invoice 992".utf8)
        try contents.write(to: file)
        let bitmap = try #require(view.host.bitmapImageRepForCachingDisplay(in: view.host.bounds))
        view.host.cacheDisplay(in: view.host.bounds, to: bitmap)
        let screenshot = try #require(bitmap.representation(using: .png, properties: [:]))
        let image = NSPasteboardItem()
        #expect(image.setData(screenshot, forType: .png))
        #expect(board.writeObjects([file as NSURL, image]))
        let files = try ChatAttachmentSource.read(from: board).map(storage.importAttachment)
        #expect(files.map(\.isImage) == [false, true])
        worker.draft.attachments = files
        enter("Check the invoice number", into: agent)
        try await clickSend(agent)
        try await view.wait(for: "managed send") { !worker.hasDraft && fixture.calls("workspace-send").count == 1 }
        let payload = try #require(fixture.calls("workspace-send").first?["payload"] as? ChatObject)
        #expect(payload["text"] as? String == attachmentPayload)
        let rendered = try #require(attachmentPayload)
        #expect(rendered.hasPrefix("Check the invoice number"))
        for file in files {
            #expect(rendered.contains(file.url.path))
            #expect(try Data(contentsOf: file.url) == (file.isImage ? screenshot : contents))
        }
        #expect((payload["route"] as? ChatObject)?["owner_state"] as? String == task.ownerState)
        #expect(root.draft.text == "rejected")
        view.host.rootView = panel(root)
        try await view.wait(for: "restored draft") { editor()?.string == "rejected" }
        let restored = try #require(editor())
        enter("Send from the Mac app", into: restored)
        try await clickSend(restored)
        try await view.wait(for: "streamed primary reply") {
            !root.hasDraft && controller.messages.last?.text == "Streamed reply from the fixture."
        }
        #expect(fixture.calls("turn/start").count == 2)
        #expect(fixture.calls("workspace-send").count == 1)
        #expect(!controller.messages.contains { $0.text == "Check the invoice number" })
        try await fixture.stopOwner()
    }
}

extension NativeSessionTests {
    @Test @MainActor func agentModalPointerSelectionReachesEveryRoleInBothRenderers() async throws {
        let fixture = try ChatProviderFixture()
        let model = GraphModel(try agentSnapshot(fixture))
        let layout = GraphLayout(rootID: GraphModel.rootID, branches: model.nodes.map(\.branch))
        #expect(layout.placements.count == 4)
        var selected: [String] = []
        for atlas in [false, true] {
            if atlas && MTLCreateSystemDefaultDevice() == nil { continue }
            let viewport = GraphViewport(
                spatial: .constant(atlas), layout: layout, nodes: model.byID, selectedID: nil,
                focus: nil, footnote: nil, revealedHistory: [],
                onSelect: { if let id = $0 { selected.append(id) } },
                onSetBranchCollapsed: { _, _ in false }, onRevealHistory: { _ in }
            )
            let view = HostedView(viewport, width: 960, height: 720)
            defer { view.close() }
            if atlas {
                // A transparent window may stop receiving Metal drawables. Click
                // four distinct positions on the same fitted, rendered frame.
                try await view.wait(for: "Atlas frame") {
                    (view.views(GraphOrbitSurface.self).first?.renderer?.draws ?? 0) > 0
                }
            } else {
                try await view.wait(for: "Flat cards") { !view.views(NSButton.self).isEmpty }
            }
            let camera = GraphCamera.fit(layout.bounds, in: view.host.bounds.size)
            for node in model.nodes {
                let center: CGPoint
                if atlas {
                    let surface = try #require(view.views(GraphOrbitSurface.self).first)
                    let tree = try #require(surface.tree)
                    let key = try #require(tree.ids.firstIndex(of: node.id))
                    let projected = surface.projected(tree.positions[key])
                    #expect(surface.hit(projected) == key)
                    let local = CGPoint(x: CGFloat(projected.x), y: surface.bounds.height - CGFloat(projected.y))
                    center = surface.convert(local, to: view.host)
                } else {
                    let frame = try #require(layout[node.id]?.frame)
                    center = camera.viewportPoint(CGPoint(x: frame.midX, y: frame.midY))
                }
                try view.click(center)
                try await view.wait(for: "\(atlas ? "Atlas" : "Flat") click on \(node.title)") { selected.last == node.id }
            }
            #expect(selected.suffix(4) == model.nodes.map(\.id)[...])
        }
    }
}
extension NativeSessionTests {
    @Test(arguments: [CGFloat(0.8), 1.0, 1.3])
    @MainActor func agentModalWindowOpensAndRestoresDraftAfterClick(scale: CGFloat) async throws {
        let fixture = try ChatProviderFixture()
        try await fixture.bind(webSocket: true)
        let snapshot = try agentSnapshot(fixture)
        let model = GraphModel(snapshot)
        let worker = try #require(model.nodes.first { $0.role == "Reviewer" })
        let task = try #require(worker.task)
        try writeAgentHistory(fixture, provider: .codex)
        _ = try agentReceipt(fixture, task: task)
        let controller = ChatController(environment: fixture.environment)
        let store = PortfolioStore(preview: true)
        controller.configure(home: fixture.home)
        defer { controller.configure(home: nil) }
        try #require(await chatEventually { controller.status == .ready })
        let size = scale > 1 ? CGSize(width: 880, height: 570) : CGSize(width: 1240, height: 800)
        let graph = AgentGraphView(snapshot: snapshot, scale: scale, onMessage: { _, _, _ in Issue.record("Unexpected delivery") },
                                   onAnswer: { _, _ in Issue.record("Unexpected answer") })
            .environmentObject(controller).environment(store).workspaceScale(scale)
        let view = HostedView(graph, width: size.width, height: size.height)
        defer { view.close() }
        let layout = GraphLayout(rootID: GraphModel.rootID, branches: model.nodes.map(\.branch))
        let logical = CGSize(width: size.width / scale, height: size.height / scale)
        let expected = GraphAgentSelection.size(in: logical)
        let camera = GraphCamera.fit(layout.bounds, in: CGSize(width: logical.width, height: logical.height - 68))
        // Send events only to this transparent window and its attached agent sheet.
        func clickAgent(_ id: String) async throws {
            let rect = try #require(layout[id]?.frame)
            let point = camera.viewportPoint(CGPoint(x: rect.midX, y: rect.midY))
            try view.click(CGPoint(x: point.x * scale, y: (point.y + 68) * scale))
            try await view.wait(for: "sheet") { view.window.attachedSheet != nil }
            view.window.attachedSheet?.alphaValue = 0
            view.window.attachedSheet?.ignoresMouseEvents = true
            try await Task.sleep(for: .milliseconds(420))
        }
        func editor(_ layer: NSView?) -> NSTextView? {
            guard let layer else { return nil }
            if let field = layer as? NSTextView, field.accessibilityIdentifier() == "graph-composer" { return field }
            for child in layer.subviews {
                if let field = editor(child) { return field }
            }
            return nil
        }
        func click(_ window: NSWindow, x: CGFloat, y: CGFloat) throws {
            let content = try #require(window.contentView)
            let position = NSPoint(x: x, y: content.isFlipped ? y : content.bounds.height - y)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: content.convert(position, to: nil),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
        }
        func close(_ window: NSWindow) async throws {
            try click(window, x: window.frame.width - 30 * scale, y: 32 * scale)
            try await view.wait(for: "agent close") { view.window.attachedSheet == nil }
        }
        try await view.wait(for: "fitted graph") { !view.views(NSButton.self).isEmpty }
        let coordinator = try #require(model.nodes.first { $0.role == "Coordinator" })
        let nodes = scale == 1 ? [worker.id, coordinator.id, "native", GraphModel.rootID, worker.id] : [worker.id]
        for (index, id) in nodes.enumerated() {
            try await clickAgent(id)
            let sheet = try #require(view.window.attachedSheet)
            let content = try #require(sheet.contentView)
            #expect(abs(content.bounds.width - expected.width * scale) < 2)
            #expect(abs(content.bounds.height - expected.height * scale) < 2)
            if id == "native" {
                #expect(editor(content) == nil)
                try await close(sheet)
                continue
            }
            let input = try #require(editor(content))
            let field = input.convert(input.visibleRect, to: content)
            #expect(content.bounds.contains(field) && !field.isEmpty)
            let title = try #require(model.byID[id]?.title)
            #expect(input.accessibilityLabel() == "Message " + title)
            let draft = "Check the payment method again"
            if index == 0 {
                input.insertText(draft, replacementRange: NSRange(location: 0, length: 0))
                try await Task.sleep(for: .milliseconds(90))
            }
            #expect(input.string == (id == worker.id ? draft : ""))
            if index == 0 {
                for offset in [254, 189, 121] {
                    try click(sheet, x: content.bounds.width - CGFloat(offset) * scale, y: 31 * scale)
                    try await view.wait(for: "Subtabs disable the chat composer") { !input.isEditable }
                    try await Task.sleep(for: .milliseconds(80))
                }
                try click(sheet, x: content.bounds.width - 313 * scale, y: 31 * scale)
                try await view.wait(for: "Chat restores the same editor") { input.isEditable && input.string == draft }
            }
            try await close(sheet)
        }
        try await fixture.stopOwner()
    }
}

extension NativeSessionTests {
    @Test(arguments: [ChatHarness.claude, .cursor])
    @MainActor func agentModalPrimarySendRequiresSameSessionReceiptAndFreshEcho(provider: ChatHarness) async throws {
        let fixture = try ChatProviderFixture()
        try fixture.mark("live")
        try fixture.mark(provider == .cursor ? "cursor-provider" : "console-provider")
        let home = try ChatRuntime.canonicalSlashHome(fixture.home)
        let state = home.appendingPathComponent("state")
        let owner: ChatObject = ["pid": 42, "started": "today"]
        let route: ChatObject = ["schema": "mx-workspace-connection.v1", "harness": provider.rawValue,
                                "owner": owner, "home": home.path, "state": state.path, "backend": "tmux"]
        let file = provider == .cursor ? state.appendingPathComponent(".chat-cursor-fixture-session.jsonl")
            : home.appendingPathComponent("fixture-session.jsonl")
        let receipt: ChatObject = ["schema": "mx-chat-activity.v1", "provider": provider.rawValue, "owner": owner,
                                  "home": home.path, "sessionID": "fixture-session", "transcriptPath": file.path]
        let path = state.appendingPathComponent(".chat-activity-\(provider.rawValue).json")
        try JSONSerialization.data(withJSONObject: route).write(to: state.appendingPathComponent("workspace-connection.json"))
        try JSONSerialization.data(withJSONObject: receipt).write(to: path)
        try Data().write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let controller = ChatController(environment: fixture.environment)
        controller.configure(home: fixture.home)
        defer { controller.configure(home: nil) }
        try #require(await chatEventually { controller.agentPrimaryBinding?.provider == provider })
        let destination = try #require(controller.agentPrimaryBinding)
        let workspace = try #require(controller.home)
        try await exercisePrimarySheet(fixture, controller: controller, provider: provider)
        #expect(fixture.calls("primary-send").count == 2)
        #expect(fixture.calls("turn/start").isEmpty && fixture.calls("workspace-send").isEmpty)
        #expect(destination.requiresConsole(text: "First\nSecond", files: []))
        #expect(destination.requiresConsole(text: String(repeating: "x", count: 513), files: []))
        await #expect(throws: ConsoleDraft.self) {
            try await controller.sendAgentPrimary("First\nSecond", attachments: [], to: destination, workspace: workspace)
        }
        #expect(fixture.calls("primary-send").count == 2)
        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("primary-uncertain"))
        try fixture.mark("primary-manual")
        await #expect(throws: ConsoleDraft.self) {
            try await controller.sendAgentPrimary("Too wide", attachments: [], to: destination, workspace: workspace)
        }
        if provider == .cursor {
            // A reconnecting Cursor can draw an echo without emitting a new prompt hook.
            // A previous, identical user message must never acknowledge this request.
            try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("primary-manual"))
            try fixture.mark("primary-missing-echo")
            do {
                _ = try await destination.submitTerminal("Review the invoice", home: home, environment: fixture.environment)
                Issue.record("A terminal receipt without a new provider echo was accepted")
            } catch let failure as ChatFailure {
                #expect(failure.isDeliveryUnconfirmed)
            }
        }
        try FileManager.default.removeItem(at: path)
        await #expect(throws: ChatFailure.self) {
            _ = try await destination.submitTerminal("Stale", home: home, environment: fixture.environment)
        }
        #expect(fixture.calls("primary-send").count == (provider == .cursor ? 4 : 3))
    }
}

extension NativeSessionTests {
    @MainActor func exercisePrimarySheet(_ fixture: ChatProviderFixture, controller: ChatController,
                                         provider: ChatHarness) async throws {
        let destination = try #require(controller.agentPrimaryBinding)
        let snapshot = try agentSnapshot(fixture, primary: provider)
        let model = GraphModel(snapshot)
        let root = GraphAgentSelection(node: try #require(model.byID[GraphModel.rootID]))
        let panel = AgentModal(selection: root, current: root.node, model: model,
                               snapshot: snapshot, readOnly: false, stale: false, submissions: GraphAnswerSubmissions(),
                               send: { _, _, _ in Issue.record("Wrong transport") },
                               answer: { _, _ in Issue.record("Unexpected answer") }, focus: {}, openTask: nil)
            .environmentObject(controller).environment(PortfolioStore(preview: true))
        let view = HostedView(panel, width: 868, height: 560)
        defer { view.close() }
        func editor() -> NSTextView? {
            view.views(NSTextView.self).first { $0.accessibilityIdentifier() == "graph-composer" && $0.isEditable }
        }
        try await view.wait(for: "ready provider editor") { root.primaryBinding == destination && editor() != nil }
        func send(_ text: String) async throws {
            let input = try #require(editor())
            input.insertText(text, replacementRange: NSRange(location: 0, length: input.string.utf16.count))
            try await Task.sleep(for: .milliseconds(80))
            view.host.layoutSubtreeIfNeeded()
            let frame = input.convert(input.bounds, to: view.host)
            try view.click(CGPoint(x: frame.maxX + 23, y: frame.minY + 17))
        }
        try await send("Review the invoice")
        try await view.wait(for: "new user echo and provider reply") {
            controller.messages.last?.text == "Received Review the invoice" && !root.hasDraft
        }
        if provider == .pi { return }
        try fixture.mark("primary-uncertain")
        try await send("Leave this draft")
        try await view.wait(for: "unconfirmed submission") { root.reviewRequired && !controller.sendingMessage }
        #expect(root.draft.text == "Leave this draft")
        #expect(fixture.calls("primary-send").count == 2)
    }
}
