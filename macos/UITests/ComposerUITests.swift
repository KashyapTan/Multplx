import AppKit
import Foundation
import ImageIO
import XCTest

extension ChatUITests {
    @MainActor @objc
    func testSettingsStayAboveComposerAtWindowAndKeyboardZoomSizes() throws {
        let app = try launch(demo: false, connectedChat: true)
        let window = app.windows["Multplx"]
        let editor = composer("chat-composer", in: app)
        try require(app.staticTexts["Previous response"], timeout: 20, message: "No fixture chat")
        XCTAssertFalse(app.buttons["chat-composer-commands"].exists)
        editor.click()
        editor.typeText("Keep this draft")
        pressReturn(app, shift: true)
        app.typeText("through a resize")
        let draft = "Keep this draft\nthrough a resize"
        try exerciseSettings(in: app, size: "Original")
        resizeWorkspace(window: window, toWidth: 850)
        app.typeKey("=", modifierFlags: .command)
        try exerciseSettings(in: app, size: "Narrow, zoomed in")
        app.typeKey("0", modifierFlags: .command)
        app.typeKey("-", modifierFlags: .command)
        try exerciseSettings(in: app, size: "Narrow, zoomed out")
        app.typeKey("0", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, draft)
    }

    @MainActor @objc
    func testSettingsStayAboveComposerInFullscreen() throws {
        let app = try launch(demo: false, connectedChat: true)
        try require(app.staticTexts["Previous response"], timeout: 20, message: "No fixture chat")
        let window = app.windows["Multplx"]
        let original = window.frame.size
        let view = app.menuBars.menuBarItems["View"]
        view.click()
        view.menuItems["Enter Full Screen"].click()
        let fullscreen = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.frame.size != original
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [fullscreen], timeout: 8), .completed)
        try exerciseSettings(in: app, size: "Fullscreen")
    }

    @MainActor
    private func exerciseSettings(in app: XCUIApplication, size: String) throws {
        let window = app.windows["Multplx"]
        let panel = composer("chat-session-picker", in: app)
        let container = composer("chat-composer-container", in: app)
        let desktopTop = try XCTUnwrap(NSScreen.screens.first).frame.maxY
        let visible = NSScreen.screens.map { screen in
            let frame = screen.visibleFrame
            return CGRect(x: frame.minX, y: desktopTop - frame.maxY, width: frame.width, height: frame.height)
        }
        let cases = [("model", "chat-session-option-model-fixture-primary"),
                     ("effort", "chat-session-option-effort-medium"),
                     ("permissions", "native-setting-option-permissions-:workspace")]
        for (setting, optionID) in cases {
            let button = app.buttons["chat-session-" + setting]
            let option = app.buttons[optionID]
            try require(button, timeout: 5, message: "No \(setting) selector")
            XCTAssertTrue(button.isHittable)
            button.click()
            try require(option, timeout: 6, message: "\(setting) list did not load")
            let bounds = panel.frame
            XCTAssertFalse(bounds.isEmpty)
            XCTAssertTrue(window.frame.contains(bounds))
            XCTAssertTrue(visible.contains { $0.contains(bounds) })
            XCTAssertLessThanOrEqual(bounds.maxY, container.frame.minY)
            XCTAssertLessThan(container.frame.minY - bounds.maxY, 20)
            XCTAssertTrue(bounds.contains(option.frame))
            XCTAssertTrue(option.isHittable)
            captureComposer(app, named: "\(size) · \(setting)")
            switch setting {
            case "model" where size == "Original":
                let close = panel.buttons["picker-close"]
                XCTAssertTrue(close.isHittable)
                close.click()
            case "model": app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
            case "effort": option.click()
            default:
                let close = panel.buttons["Close"]
                XCTAssertTrue(close.isHittable)
                XCTAssertTrue(bounds.contains(close.frame))
                window.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)).click()
            }
            try requireDismissal(of: panel, message: "\(setting) picker did not dismiss")
        }
    }

    @MainActor @objc
    func testClickSendFromChatDeliversOnlyToTheVisibleConversation() async throws {
        let app = try launch(demo: false, connectedChat: true, composerGraph: true)
        try require(app.staticTexts["Previous response"], timeout: 20, message: "No fixture chat")
        prepareClipboard()
        let home = try composerFixture().appendingPathComponent("Workspace")
        let scope = home.appendingPathComponent("Coordinator Home")
        let root = composer("chat-composer", in: app)
        let draft = "Composer root click in Chat"
        root.click()
        paste(draft as NSString, in: app)
        let coordinator = workerChatButton(taskKey: home.path + "#task:coordinator", in: app)
        let worker = workerChatButton(taskKey: scope.path + "#task:nested", in: app)
        try require(coordinator, timeout: 8, message: "No scoped coordinator in Chat")
        coordinator.click()
        let editor = composer("worker-composer", in: app)
        try require(editor, timeout: 5, message: "No coordinator composer")
        let first = "Click from Chat to coordinator"
        clickWorkerControl(editor, in: app)
        app.typeText(first)
        worker.click()
        let ok = app.windows["Multplx"].sheets.buttons["OK"]
        try require(ok, timeout: 5, message: "Switching agents must protect an unsent draft")
        ok.click()
        XCTAssertEqual(editor.value as? String, first)
        try await clickSend(in: app, editorID: "worker-composer", message: first, task: "coordinator", owner: home)

        worker.click()
        let second = "Click from Chat to nested worker"
        let file = try composerFixture().appendingPathComponent("For Nested Worker.txt")
        let send = app.buttons["worker-composer-send"]
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Send to Nested Fixture Worker"), object: send)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed)
        clickWorkerControl(editor, in: app)
        paste(fileItem(file), in: app)
        try require(app.buttons["Remove For Nested Worker.txt"], timeout: 6, message: "Missing worker attachment")
        clickWorkerControl(editor, in: app)
        paste(second as NSString, in: app)
        let body = try await clickSend(in: app, editorID: "worker-composer", message: second, task: "nested", owner: scope)
        let received = try await attachedFile(named: file.lastPathComponent, in: body)
        XCTAssertEqual(received, Data("Exact bytes for the nested worker\n".utf8))

        app.buttons["chat-orchestrator"].click()
        try require(root, timeout: 5, message: "Primary conversation did not return")
        XCTAssertEqual(root.value as? String, draft)
        try await clickSend(in: app, editorID: "chat-composer", message: draft)
    }

    @MainActor @objc
    func testTwoTurnsStayWithEachRecipientWhenSwitchingChatAndOpeningGraphHistory() async throws {
        let app = try launch(demo: false, connectedChat: true, composerGraph: true,
                             extraEnvironment: ["MX_TEST_REPLY_THREADS": "1"])
        try require(app.staticTexts["Previous response"], timeout: 20, message: "No connected chat")
        let home = try composerFixture().appendingPathComponent("Workspace")
        let scope = home.appendingPathComponent("Coordinator Home")
        let recipients = [("Orchestrator", nil as String?, home),
                          ("Fixture Coordinator", "coordinator", home),
                          ("Nested Fixture Worker", "nested", scope)]
        prepareClipboard()
        for round in 1...2 {
            for (name, task, owner) in recipients {
                let editorID = task == nil ? "chat-composer" : "worker-composer"
                let editor = composer(editorID, in: app)
                if let task {
                    let button = workerChatButton(taskKey: owner.path + "#task:" + task, in: app)
                    try require(button, timeout: 5, message: "Missing agent in sidebar")
                    button.click()
                    let send = app.buttons[editorID + "-send"]
                    let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Send to " + name),
                                                            object: send)
                    XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed)
                } else if round == 2 {
                    app.buttons["chat-orchestrator"].click()
                }
                try require(editor, timeout: 5, message: "Missing composer for \(name)")
                if round == 2 {
                    try require(app.staticTexts["Reply to \(name) round 1"], timeout: 8,
                                message: "Reopened the wrong transcript for \(name)")
                }
                XCTAssertEqual(editor.value as? String, "")
                let message = "\(name) round \(round)"
                if task == nil { editor.click() } else { clickWorkerControl(editor, in: app) }
                paste(message as NSString, in: app)
                try await clickSend(in: app, editorID: editorID, message: message, task: task, owner: owner)
                let reply = app.staticTexts["Reply to " + message]
                try require(reply, timeout: 12, message: "No visible assistant response to \(message)")
                // Plain transcript text is not an interactive control. Verify its
                // full line is between the conversation header and editor.
                let window = app.windows["Multplx"]
                let header = window.buttons["chat-sidebar-toggle"]
                let frame = reply.frame
                XCTAssertFalse(frame.isEmpty)
                XCTAssertTrue(window.frame.contains(frame))
                XCTAssertGreaterThanOrEqual(frame.minY, header.frame.maxY)
                XCTAssertLessThan(frame.maxY, editor.frame.minY)
                XCTAssertEqual(app.staticTexts.matching(identifier: message).count, 1, "Optimistic echo duplicated")
                for (other, _, _) in recipients where other != name {
                    for turn in 1...round {
                        let foreign = "\(other) round \(turn)"
                        XCTAssertFalse(app.staticTexts[foreign].exists)
                        XCTAssertFalse(app.staticTexts["Reply to " + foreign].exists)
                    }
                }
                captureComposer(app, named: "Visible reply · \(message)")
            }
        }

        app.buttons["workspace-tab-agents"].click()
        try require(app.staticTexts["Agent hierarchy"], timeout: 6, message: "No graph")
        chooseGraphNode("Nested Fixture Worker", in: app)
        let preview = app.windows["Multplx"].sheets.firstMatch
        try require(preview.staticTexts["Reply to Nested Fixture Worker round 2"], timeout: 8,
                    message: "Missing the worker's latest reply in the graph sheet")
        XCTAssertFalse(preview.staticTexts["Reply to Fixture Coordinator round 2"].exists)
        try require(app.staticTexts["Reply to Nested Fixture Worker round 1"], timeout: 5,
                    message: "Graph history did not include the first worker turn")
        let editor = composer("graph-composer", in: app)
        editor.click()
        editor.typeText("A third review")
        app.buttons["graph-composer-send"].click()
        try require(preview.staticTexts["Reply to A third review"], timeout: 10,
                    message: "A new worker reply never appeared in the open agent chat")
        preview.buttons["Close details"].click()
        try requireDismissal(of: preview, message: "Graph composer remained open")
    }

    @MainActor @objc
    func testClickSendFromHierarchyAndOrbitDeliversOnlyToSelectedRecipient() async throws {
        let app = try launch(demo: false, connectedChat: true, composerGraph: true)
        try require(app.staticTexts["Previous response"], timeout: 20, message: "No fixture chat")
        app.buttons["workspace-tab-agents"].click()
        try require(app.staticTexts["Agent hierarchy"], timeout: 8, message: "No hierarchy")
        let home = try composerFixture().appendingPathComponent("Workspace")
        let toggle = app.buttons["graph-orbit-toggle"]
        let editor = composer("graph-composer", in: app)
        let label = composer("graph-message-recipient", in: app)
        let targets = [("Orchestrator", nil as String?, home),
                       ("Fixture Coordinator", "coordinator", home),
                       ("Nested Fixture Worker", "nested", home.appendingPathComponent("Coordinator Home"))]
        for orbit in [false, true] {
            let mode = orbit ? "Orbit" : "Flat"
            for (name, task, owner) in targets {
                app.buttons["Fit hierarchy"].click()
                chooseGraphNode(name, in: app)
                let sheet = app.windows["Multplx"].sheets.firstMatch
                try require(sheet, timeout: 5, message: "The card did not open a modal")
                if orbit {
                    sheet.buttons["Center this agent"].click()
                    try requireDismissal(of: sheet, message: "The focused card did not close")
                    toggle.click()
                    let reset = app.buttons["Reset orbit"]
                    let unavailable = app.staticTexts["3D view unavailable"]
                    if unavailable.waitForExistence(timeout: 2) {
                        app.windows["Multplx"].sheets.buttons["OK"].click()
                        XCTAssertFalse(reset.exists)
                        XCTAssertTrue(app.buttons["graph-message"].isHittable)
                        captureComposer(app, named: "Metal unavailable · flat fallback retained")
                        return
                    }
                    try require(reset, timeout: 5, message: "Orbit did not open")
                    // Center this agent sets the requested node at the Atlas camera origin.
                    let window = app.windows["Multplx"]
                    let origin = window.staticTexts["Agent hierarchy"].frame.minY + 54
                    let offset = (window.frame.maxY + origin) / 2 - 12 - window.frame.minY
                    window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
                        .withOffset(CGVector(dx: 0, dy: offset)).click()
                }
                try require(editor, timeout: 6, message: "No modal composer for \(name)")
                XCTAssertEqual(label.value as? String ?? label.label, "To " + name)
                XCTAssertFalse(app.buttons["graph-composer-send"].isEnabled)
                XCTAssertTrue(sheet.buttons["agent-tab-chat"].isSelected)
                XCTAssertFalse(sheet.buttons["chat-session-model"].exists)
                XCTAssertFalse(sheet.buttons["chat-session-effort"].exists)
                XCTAssertFalse(sheet.buttons["chat-session-permissions"].exists)
                if task == nil && !orbit {
                    XCTAssertTrue(sheet.staticTexts["Previous response"].exists)
                    sheet.buttons["agent-tab-tasks"].click()
                    try require(sheet.staticTexts["Fixture Coordinator"], timeout: 4, message: "Missing delegated task")
                    sheet.buttons["agent-tab-activity"].click()
                    XCTAssertTrue(sheet.buttons["agent-tab-activity"].isSelected)
                    sheet.buttons["agent-tab-details"].click()
                    let copyPath = sheet.buttons["copy-path"]
                    try require(copyPath, timeout: 4, message: "Details did not offer the workspace location")
                    XCTAssertEqual(copyPath.label, "Copy workspace path")
                    XCTAssertFalse(sheet.staticTexts[home.path].exists)
                    prepareClipboard()
                    copyPath.click()
                    XCTAssertEqual(NSPasteboard.general.string(forType: .string), home.path)
                    XCTAssertEqual(copyPath.label, "Path copied")
                    sheet.buttons["agent-tab-chat"].click()
                    try require(editor, timeout: 4, message: "The Chat tab was lost")
                }
                let message = "Composer root click \(mode) to \(name)"
                editor.click()
                editor.typeText(message)
                captureComposer(app, named: "\(mode) · \(name) before Send")
                try await clickSend(in: app, editorID: "graph-composer", message: message, task: task, owner: owner)
                sheet.buttons["Close details"].click()
                try requireDismissal(of: sheet, message: "Agent modal did not close")
                if orbit { toggle.click() }
            }
        }
    }

    @MainActor @objc
    func testWorkerMissingReceiptAndRootRejectionKeepSeparateAgentDraftsUntilRecovery() async throws {
        let first = "Check the nested invoice"
        let app = try launch(demo: false, connectedChat: true, composerGraph: true,
                             extraEnvironment: ["MX_TEST_REPLY_THREADS": "1", "MX_TEST_LOSE_WORKER_RECEIPT": first])
        try require(app.staticTexts["Previous response"], timeout: 20, message: "No fixture chat")
        app.buttons["workspace-tab-agents"].click()
        try require(app.staticTexts["Agent hierarchy"], timeout: 8, message: "No hierarchy")
        let sheet = app.windows["Multplx"].sheets.firstMatch
        let editor = composer("graph-composer", in: app)
        let send = sheet.buttons["graph-composer-send"]
        let review = sheet.buttons["I checked the conversation · Enable sending"]
        let before = try await composerCalls().count

        // A definite rejection should leave an editable draft without a review gate.
        chooseGraphNode("Orchestrator", in: app)
        try require(editor, timeout: 5, message: "Missing root composer")
        editor.click()
        editor.typeText("rejected")
        send.click()
        try require(sheet.staticTexts["Fixture rejected the turn"], timeout: 8, message: "Missing rejection")
        XCTAssertEqual(editor.value as? String, "rejected")
        XCTAssertTrue(send.isEnabled)
        XCTAssertFalse(review.exists)
        sheet.buttons["Close details"].click()
        try requireDismissal(of: sheet, message: "Cannot close the rejected draft")

        // The worker replies even though the send command returned no receipt.
        chooseGraphNode("Nested Fixture Worker", in: app)
        try require(editor, timeout: 5, message: "Missing nested worker composer")
        XCTAssertEqual(editor.value as? String, "")
        editor.click()
        editor.typeText(first)
        send.click()
        try require(review, timeout: 8, message: "Missing review after an unconfirmed write")
        try require(sheet.staticTexts["Reply to " + first], timeout: 10, message: "Missing worker reply")
        XCTAssertEqual(editor.value as? String, first)
        XCTAssertFalse(send.isEnabled)
        editor.click()
        pressReturn(app)
        captureComposer(app, named: "Unconfirmed worker send with a verified reply")
        sheet.buttons["agent-tab-tasks"].click()
        try require(sheet.staticTexts["Nested Fixture Worker"], timeout: 4, message: "Missing worker assignment")
        XCTAssertFalse(sheet.staticTexts["Fixture Coordinator"].exists)
        sheet.buttons["agent-tab-details"].click()
        try require(sheet.staticTexts["Fixture Coordinator"], timeout: 4, message: "Missing worker parent")
        sheet.buttons["Close details"].click()
        try requireDismissal(of: sheet, message: "Cannot close the unconfirmed draft")

        chooseGraphNode("Orchestrator", in: app)
        try require(editor, timeout: 5, message: "Missing rejected draft")
        XCTAssertEqual(editor.value as? String, "rejected")
        XCTAssertFalse(review.exists)
        XCTAssertFalse(sheet.staticTexts["Reply to " + first].exists)
        editor.click()
        app.typeKey("a", modifierFlags: .command)
        let corrected = "Send from the Mac app"
        editor.typeText(corrected)
        try await clickSend(in: app, editorID: "graph-composer", message: corrected)
        try require(sheet.staticTexts["Streamed reply from the fixture."], timeout: 8, message: "No corrected reply")
        sheet.buttons["Close details"].click()
        try requireDismissal(of: sheet, message: "Cannot return to worker")

        chooseGraphNode("Nested Fixture Worker", in: app)
        try require(review, timeout: 5, message: "Reopening the agent bypassed review")
        try require(sheet.staticTexts["Reply to " + first], timeout: 8, message: "Cannot review worker history")
        XCTAssertTrue(sheet.buttons["agent-tab-chat"].isSelected)
        XCTAssertEqual(editor.value as? String, first)
        XCTAssertFalse(send.isEnabled)
        review.click()
        try requireDismissal(of: review, message: "Checking the conversation did not re-enable sending")
        XCTAssertTrue(send.isEnabled)
        editor.click()
        app.typeKey("a", modifierFlags: .command)
        let followUp = "Confirm the invoice date"
        editor.typeText(followUp)
        let owner = try composerFixture().appendingPathComponent("Workspace/Coordinator Home")
        try await clickSend(in: app, editorID: "graph-composer", message: followUp, task: "nested", owner: owner)
        try require(sheet.staticTexts["Reply to " + followUp], timeout: 10, message: "Worker did not receive follow-up")
        let attempts = try await messageAttempts(since: before)
        XCTAssertEqual(attempts.compactMap { $0["method"] as? String },
                       ["turn/start", "workspace-send", "turn/start", "workspace-send"])
        let workerCalls = attempts.filter { $0["method"] as? String == "workspace-send" }
        for call in workerCalls { try assertManagedRoute(call, task: "nested", home: owner) }
        XCTAssertEqual(workerCalls.compactMap { ($0["payload"] as? [String: Any])?["text"] as? String }, [first, followUp])
    }

    private func messageAttempts(since before: Int) async throws -> [[String: Any]] {
        try await composerCalls().dropFirst(before).filter {
            ["turn/start", "workspace-send", "turn/steer", "thread/queue/add", "primary-send", "queue"]
                .contains($0["method"] as? String ?? "")
        }
    }

    /// Observe both fixture transports since the click. This catches duplicate delivery
    /// and accidental forwarding to a second recipient even when the UI looks correct.
    @MainActor @discardableResult
    private func clickSend(in app: XCUIApplication, editorID: String, message: String,
                           task: String? = nil, owner: URL? = nil) async throws -> String {
        let send = app.buttons[editorID + "-send"]
        let editor = composer(editorID, in: app)
        XCTAssertEqual(editor.value as? String, message)
        let before = try await composerCalls().count
        XCTAssertTrue(send.isEnabled)
        if editorID == "worker-composer" {
            clickWorkerControl(send, in: app)
        } else {
            XCTAssertTrue(send.isHittable)
            send.click()
        }
        if editorID == "graph-composer" {
            let accepted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == ''"), object: editor)
            XCTAssertEqual(XCTWaiter.wait(for: [accepted], timeout: 8), .completed)
            XCTAssertTrue(editor.exists)
        } else {
            try require(app.staticTexts[message], timeout: 8, message: "No accepted message in \(editorID)")
            XCTAssertEqual(editor.value as? String, "")
        }
        let deliveries = try await messageAttempts(since: before)
        XCTAssertEqual(deliveries.count, 1)
        let call = try XCTUnwrap(deliveries.first)
        if let task {
            XCTAssertEqual(call["method"] as? String, "workspace-send")
            try assertManagedRoute(call, task: task, home: XCTUnwrap(owner))
            let payload = try XCTUnwrap(call["payload"] as? [String: Any])
            let text = try XCTUnwrap(payload["text"] as? String)
            XCTAssertTrue(text == message || text.hasPrefix(message + "\n\n"))
            return text
        }
        XCTAssertEqual(call["method"] as? String, "turn/start")
        let request = try XCTUnwrap(call["request"] as? [String: Any])
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["threadId"] as? String, "7591f52a-4782-436e-b841-2c353913a0c3")
        let inputs = try XCTUnwrap(params["input"] as? [[String: Any]])
        XCTAssertEqual(inputs.first?["text"] as? String, message)
        return message
    }

    @MainActor @objc
    func testSlashAutocompleteOpensTheCodexModelAndEffortPickers() async throws {
        let app = try launch(demo: false, connectedChat: true, composerGraph: true)
        XCTAssertTrue(app.staticTexts["Previous response"].waitForExistence(timeout: 20))
        let priorUpdates = try await codexSettingsUpdates().count
        let editor = composer("chat-composer", in: app)
        editor.click()
        editor.typeText("/mo")
        XCTAssertTrue(app.buttons["chat-composer-slash-model"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["chat-composer-slash-thinking"].exists)
        app.typeKey(XCUIKeyboardKey.downArrow.rawValue, modifierFlags: [])
        pressReturn(app)
        let modelPicker = app.popUpButtons["slash-model-picker"]
        try require(modelPicker, timeout: 5, message: "The Codex model picker did not open")
        XCTAssertTrue(app.popUpButtons["slash-effort-picker"].exists)
        app.buttons["slash-model-apply"].click()
        try requireDismissal(of: modelPicker)
        let modelUpdates = try await codexSettingsUpdates()
        XCTAssertEqual(modelUpdates.count, priorUpdates + 1)
        let modelSettings = try XCTUnwrap(modelUpdates.last)
        XCTAssertEqual(modelSettings["threadId"] as? String, "7591f52a-4782-436e-b841-2c353913a0c3")
        XCTAssertEqual(modelSettings["model"] as? String, "fixture-primary")
        XCTAssertEqual(modelSettings["effort"] as? String, "medium")
        let rootPrompt = try await composerCall(method: "turn/start", containing: "/model")
        XCTAssertNil(rootPrompt)

        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Agent hierarchy"].waitForExistence(timeout: 8))
        app.buttons["graph-message"].click()
        let graphEditor = composer("graph-composer", in: app)
        XCTAssertTrue(graphEditor.waitForExistence(timeout: 5))
        graphEditor.click()
        graphEditor.typeText("/eff")
        XCTAssertFalse(app.buttons["graph-composer-slash-effort"].exists)
        app.buttons["Close details"].click()
        try requireDismissal(of: graphEditor)
        app.typeKey("1", modifierFlags: .command)
        editor.click()
        editor.typeText("/eff")
        let effort = app.buttons["chat-composer-slash-effort"]
        XCTAssertTrue(effort.waitForExistence(timeout: 5))
        effort.click()
        let effortPicker = app.popUpButtons["slash-effort-picker"]
        try require(effortPicker, timeout: 5, message: "The Codex effort picker did not open")
        XCTAssertFalse(modelPicker.exists)
        app.buttons["slash-model-apply"].click()
        try requireDismissal(of: effortPicker)
        let effortUpdates = try await codexSettingsUpdates()
        XCTAssertEqual(effortUpdates.count, priorUpdates + 2)
        let effortSettings = try XCTUnwrap(effortUpdates.last)
        XCTAssertEqual(effortSettings["threadId"] as? String, modelSettings["threadId"] as? String)
        XCTAssertNil(effortSettings["model"])
        XCTAssertEqual(effortSettings["effort"] as? String, "medium")
        let graphPrompt = try await composerCall(method: "turn/start", containing: "/effort")
        XCTAssertNil(graphPrompt)
    }

    @MainActor @objc
    func testCodexPermissionsRequireConfirmationAndKeepTheComposerDraft() async throws {
        let app = try launch(demo: false, connectedChat: true)
        try require(app.staticTexts["Previous response"], timeout: 20, message: "The fixture chat did not connect")
        let editor = composer("chat-composer", in: app)
        editor.click()
        let draft = "Draft to keep through permissions"
        editor.typeText(draft)
        let before = try await codexPermissionUpdates()

        let permissions = app.buttons["chat-session-permissions"]
        try require(permissions, timeout: 5, message: "The permissions control did not appear")
        permissions.click()
        let workspace = app.buttons["native-setting-option-permissions-:workspace"]
        try require(workspace, timeout: 5, message: "The workspace profile did not appear")
        let selected = app.buttons["native-setting-option-permissions-:read-only"]
        XCTAssertTrue(selected.label.hasPrefix("Read only"))
        XCTAssertEqual(selected.value as? String, "Current")
        XCTAssertFalse(selected.isEnabled)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", ":read-only")).firstMatch.exists)
        let denied = app.buttons["native-setting-option-permissions-:danger-full-access"]
        XCTAssertTrue(denied.exists)
        XCTAssertTrue(denied.label.hasPrefix("Full access"))
        XCTAssertFalse(denied.isEnabled)
        captureComposer(app, named: "Codex permissions · current profile")

        let options = app.scrollViews["native-setting-options"]
        let close = app.buttons["Close"]
        let footerFrame = close.frame
        let reviewer = app.buttons["native-setting-option-approvalsReviewer-auto_review"]
        for _ in 0..<5 where !options.frame.contains(reviewer.frame) {
            options.scroll(byDeltaX: 0, deltaY: -500)
        }
        XCTAssertTrue(reviewer.isHittable)
        XCTAssertLessThanOrEqual(reviewer.frame.maxY, options.frame.maxY)
        XCTAssertTrue(close.isHittable)
        XCTAssertEqual(close.frame, footerFrame)
        captureComposer(app, named: "Codex permissions · approval reviewer")
        for _ in 0..<5 where !options.frame.contains(workspace.frame) {
            options.scroll(byDeltaX: 0, deltaY: 500)
        }
        XCTAssertTrue(workspace.isHittable)

        workspace.click()
        let confirm = app.buttons["Confirm change"]
        try require(confirm, timeout: 5, message: "The profile change did not require confirmation")
        let unconfirmed = try await codexPermissionUpdates()
        XCTAssertEqual(unconfirmed.count, before.count)
        app.buttons["Back"].click()
        XCTAssertFalse(confirm.exists)
        let cancelled = try await codexPermissionUpdates()
        XCTAssertEqual(cancelled.count, before.count)
        workspace.click()
        confirm.click()
        try requireDismissal(of: workspace)

        let updates = try await codexPermissionUpdates()
        XCTAssertEqual(updates.count, before.count + 1)
        let update = try XCTUnwrap(updates.last)
        XCTAssertEqual(update["permissions"] as? String, ":workspace")
        XCTAssertEqual(update["threadId"] as? String, "7591f52a-4782-436e-b841-2c353913a0c3")
        XCTAssertEqual(editor.value as? String, draft)
        app.typeText(" after")
        XCTAssertEqual(editor.value as? String, draft + " after")
    }

    @MainActor @objc
    func testWorkerSlashCommandsUseTheSelectedHarnessAndExactNestedPane() async throws {
        let fixture = try composerFixture()
        let owner = fixture.appendingPathComponent("Workspace/Coordinator Home")
        let app = try launch(demo: false, connectedChat: true, composerGraph: true)
        app.typeKey("3", modifierFlags: .command)
        let search = app.textFields["task-search"]
        try require(search, timeout: 20, message: "Task browser did not open")
        search.click()
        search.typeText("Nested Fixture Worker")
        try require(app.staticTexts["Nested Fixture Worker"], timeout: 5, message: "Missing nested worker")
        app.buttons["task-message-agent"].click()
        let graph = composer("graph-composer", in: app)
        try require(graph, timeout: 5, message: "The nested worker Graph composer did not open")
        graph.click()
        graph.typeText("/")
        try require(app.buttons["graph-composer-slash-access"], timeout: 5, message: "The Claude command list did not open")
        XCTAssertFalse(app.buttons["graph-composer-slash-daybreak"].exists)
        graph.typeText("eff")
        let effort = app.buttons["graph-composer-slash-effort"]
        try require(effort, timeout: 5, message: "The Graph composer did not offer /effort")
        effort.click()
        let graphCommand = try await waitForComposerCall(method: "worker-slash", containing: "/effort")
        XCTAssertEqual(graphCommand["pane"] as? String, "%101")
        let route = try await waitForComposerCall(method: "workspace-console", containing: "attempt-nested")
        try assertManagedRoute(route, task: "nested", home: owner)
        XCTAssertEqual((route["payload"] as? [String: Any])?["harness"] as? String, "claude")
        let graphPrompt = try await composerCall(method: "workspace-send", containing: "/effort")
        XCTAssertNil(graphPrompt)
        let closeConsole = app.buttons["Back to chat"]
        try require(closeConsole, timeout: 5, message: "The provider console did not open")
        closeConsole.click()
        try requireDismissal(of: closeConsole, message: "The provider console did not close")
        let cancelGraph = app.buttons["Cancel"]
        try require(cancelGraph, timeout: 5, message: "The Graph composer did not return after closing the console")
        cancelGraph.click()
        try requireDismissal(of: graph, message: "The Graph composer did not close")
        app.typeKey("1", modifierFlags: .command)

        let chat = workerChatButton(taskKey: owner.path + "#task:nested", in: app)
        try require(chat, timeout: 8, message: "Chat did not show the selected nested worker conversation button")
        chat.click()
        let worker = composer("worker-composer", in: app)
        try require(worker, timeout: 5, message: "The nested worker Chat composer did not open")
        clickWorkerControl(worker, in: app)
        app.typeText("/mo")
        XCTAssertEqual(worker.value as? String, "/mo")
        let model = app.buttons["worker-composer-slash-model"]
        try require(model, timeout: 5, message: "The worker Chat composer did not offer /model")
        clickWorkerControl(model, in: app)
        let chatCommand = try await waitForComposerCall(method: "worker-slash", containing: "/model")
        XCTAssertEqual(chatCommand["pane"] as? String, "%101")
        let prompt = try await composerCall(method: "workspace-send", containing: "/model")
        XCTAssertNil(prompt)
    }

    @MainActor @objc
    func testChatPicksFileAndSendsItsContents() async throws {
        let fixture = try composerFixture()
        let app = try launch(demo: false, connectedChat: true)
        XCTAssertTrue(app.staticTexts["Previous response"].waitForExistence(timeout: 20))

        let directory = fixture.appendingPathComponent("Picker Files", isDirectory: true)
        let picked = directory.appendingPathComponent("Picked Report.txt")
        app.buttons["chat-composer-attach"].click()
        let panel = app.windows["Multplx"].sheets["open-panel"]
        let attach = panel.buttons["OKButton"]
        XCTAssertTrue(attach.waitForExistence(timeout: 8))

        // Column view can leave the current folder several columns off screen after Go to Folder.
        let viewOptions = app.descendants(matching: .any).matching(identifier: "View Options").firstMatch
        if viewOptions.exists, viewOptions.label.localizedCaseInsensitiveContains("column") {
            viewOptions.click()
            let list = viewOptions.descendants(matching: .menuItem).matching(
                NSPredicate(format: "identifier == %@ OR title == %@", "cmdViewAsList:", "List")
            ).firstMatch
            try require(list, timeout: 5, message: "The picker view menu did not offer list view")
            list.click()
        }

        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(directory.path)
        pressReturn(app)
        let fileName = picked.lastPathComponent
        let pickedRow = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ OR value == %@", fileName, fileName)
        ).firstMatch
        try require(pickedRow, timeout: 8, message: "The picker did not show the fixture file")
        pickedRow.click()
        attach.click()
        try require(app.buttons["Remove Picked Report.txt"], timeout: 8, message: "The picker did not add the file")

        let editor = composer("chat-composer", in: app)
        let request = "Composer root picker test"
        editor.click()
        editor.typeText(request)
        pressReturn(app)

        let inputs = try await rootMessageInput(containing: request)
        let text = try XCTUnwrap(inputs.first?["text"] as? String)
        let copiedFile = try await attachedFile(named: fileName, in: text)
        XCTAssertEqual(copiedFile, Data("Picked attachment bytes.\n".utf8))
        XCTAssertTrue(app.staticTexts[fileName].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Remove Picked Report.txt"].exists)
    }

    @MainActor @objc
    func testChatPastesImageFileAndTextAndSendsOnReturn() async throws {
        let fixture = try composerFixture()
        let app = try launch(demo: false, connectedChat: true)
        XCTAssertTrue(app.staticTexts["Previous response"].waitForExistence(timeout: 20))
        prepareClipboard()

        let clipboardFile = fixture.appendingPathComponent("Clipboard report bin.dat")
        let clipboardBytes = Data([0x11, 0x23, 0x00, 0xAE, 0x0A])
        let editor = composer("chat-composer", in: app)
        assertComposerAlignment("chat-composer", in: app)
        let singleLine = editor.frame
        let composerBounds = composer("chat-composer-container", in: app).frame
        XCTAssertEqual(composerBounds.minX, app.staticTexts["Previous response"].frame.minX, accuracy: 2)
        XCTAssertEqual(composerBounds.minX + 20, app.staticTexts["Previous request"].frame.minX, accuracy: 2)
        editor.click()
        paste(fileItem(clipboardFile), in: app)
        XCTAssertTrue(app.buttons["Remove Clipboard report bin.dat"].waitForExistence(timeout: 8))

        let removed = fixture.appendingPathComponent("Remove me.txt")
        paste(fileItem(removed), in: app)
        let removeButton = app.buttons["Remove Remove me.txt"]
        XCTAssertTrue(removeButton.waitForExistence(timeout: 8))
        removeButton.click()
        XCTAssertFalse(removeButton.exists)

        let imageBytes = try composerImagePNG()
        let image = NSPasteboardItem()
        XCTAssertTrue(image.setData(imageBytes, forType: .png))
        editor.click()
        paste(image, in: app)
        let preview = app.buttons["Preview Pasted Image.png"]
        XCTAssertTrue(preview.waitForExistence(timeout: 8))
        preview.click()
        let previewImage = composer("attachment-image-preview", in: app)
        XCTAssertTrue(previewImage.waitForExistence(timeout: 5))
        captureComposer(app, named: "Chat attachment chips and image preview")
        app.buttons["attachment-preview-close"].click()
        XCTAssertTrue(previewImage.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Remove Pasted Image.png"].exists)
        preview.click()
        XCTAssertTrue(previewImage.waitForExistence(timeout: 5))
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertFalse(previewImage.exists)

        editor.click()
        paste("Composer root attachment test" as NSString, in: app)
        pressReturn(app, shift: true)
        editor.typeText("Second line")
        let request = "Composer root attachment test\nSecond line"
        XCTAssertEqual(editor.value as? String, request)
        XCTAssertGreaterThan(editor.frame.height, singleLine.height + 10)
        assertComposerAlignment("chat-composer", in: app, hasAttachments: true)
        captureComposer(app, named: "Chat composer with two lines and attachments")
        pressReturn(app)

        let inputs = try await rootMessageInput(containing: request)
        let text = try XCTUnwrap(inputs.first?["text"] as? String)
        XCTAssertFalse(text.contains("Remove me.txt"))
        let actualPasted = try await attachedFile(named: clipboardFile.lastPathComponent, in: text)
        XCTAssertEqual(actualPasted, clipboardBytes)
        let localImage = try XCTUnwrap(inputs.first { $0["type"] as? String == "localImage" }?["path"] as? String)
        let actualImage = try await fixtureResponse("attachment", query: [.init(name: "path", value: localImage)])
        XCTAssertEqual(actualImage, imageBytes)

        XCTAssertTrue(app.staticTexts[request].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts[clipboardFile.lastPathComponent].exists)
        XCTAssertTrue(app.buttons["Preview Pasted Image.png"].exists)
        XCTAssertFalse(app.buttons["Remove Pasted Image.png"].exists)
    }

    @MainActor @objc
    func testChatEditsAndRetriesTheSelectedMessageWithoutReplacingDraftOrAttachments() async throws {
        let fixture = try composerFixture()
        let app = try launch(demo: false, connectedChat: true)
        XCTAssertTrue(app.staticTexts["Previous response"].waitForExistence(timeout: 20))
        prepareClipboard()

        let file = fixture.appendingPathComponent("Clipboard report bin.dat")
        let editor = composer("chat-composer", in: app)
        let original = "Composer root replay with attachment"
        let edited = "Composer root revised with attachment"
        editor.click()
        paste(fileItem(file), in: app)
        XCTAssertTrue(app.buttons["Remove " + file.lastPathComponent].waitForExistence(timeout: 8))
        editor.typeText(original)
        pressReturn(app)
        let originalInput = try await rootMessageInput(containing: original)
        let originalText = try XCTUnwrap(originalInput.first?["text"] as? String)
        let originalManifest = try attachmentManifest(in: originalText)
        let originalBytes = try await attachedFile(named: file.lastPathComponent, in: originalText)

        let pendingDraft = "Keep this separate draft"
        editor.click()
        editor.typeText(pendingDraft)
        let row = userMessage(original, in: app)
        let editButton = row.buttons["chat-message-edit"]
        try require(editButton, timeout: 8, message: "The original message did not offer Edit")
        editButton.click()
        let edit = composer("chat-message-edit-draft", in: app)
        try require(edit, timeout: 5, message: "The edit popover did not open")
        XCTAssertEqual(edit.value as? String, original)
        let send = app.buttons["chat-message-action-send"]
        XCTAssertFalse(send.isEnabled)
        edit.click()
        app.typeKey("a", modifierFlags: .command)
        edit.typeText(edited)
        captureComposer(app, named: "Edit message with original attachment")
        app.buttons["chat-message-action-cancel"].click()
        try requireDismissal(of: edit, message: "Cancel did not close the message editor")
        XCTAssertEqual(editor.value as? String, pendingDraft)
        let cancelled = try await composerCall(method: "turn/start", containing: edited)
        XCTAssertNil(cancelled)

        editButton.click()
        try require(edit, timeout: 5, message: "The message editor did not reopen")
        edit.click()
        app.typeKey("a", modifierFlags: .command)
        edit.typeText(edited)
        send.click()
        let editedInput = try await rootMessageInput(containing: edited)
        let editedText = try XCTUnwrap(editedInput.first?["text"] as? String)
        XCTAssertTrue(editedText.hasPrefix(edited + "\n\n"))
        XCTAssertEqual(try attachmentManifest(in: editedText), originalManifest)
        let editedBytes = try await attachedFile(named: file.lastPathComponent, in: editedText)
        XCTAssertEqual(editedBytes, originalBytes)
        try require(userMessage(edited, in: app), timeout: 5, message: "The edited message did not appear as a new turn")
        XCTAssertTrue(row.exists)
        XCTAssertEqual(editor.value as? String, pendingDraft)

        userMessage(edited, in: app).buttons["chat-message-retry"].click()
        try require(send, timeout: 5, message: "Retry did not offer confirmation")
        XCTAssertEqual(send.label, "Send again")
        captureComposer(app, named: "Retry message confirmation")
        send.click()
        try requireDismissal(of: send, message: "Retry did not close after confirmed delivery")
        let duplicates = app.staticTexts.matching(identifier: edited)
        let twice = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == 2"), object: duplicates)
        XCTAssertEqual(XCTWaiter.wait(for: [twice], timeout: 8), .completed)
        let replayed = try await rootMessageInput(containing: edited)
        let replayedText = try XCTUnwrap(replayed.first?["text"] as? String)
        XCTAssertTrue(replayedText.hasPrefix(edited + "\n\n"))
        XCTAssertEqual(try attachmentManifest(in: replayedText), originalManifest)
        let replayedBytes = try await attachedFile(named: file.lastPathComponent, in: replayedText)
        XCTAssertEqual(replayedBytes, originalBytes)
        XCTAssertEqual(editor.value as? String, pendingDraft)
    }

    @MainActor @objc
    func testGraphEnterSendsToRootCoordinatorAndNestedWorker() async throws {
        let fixture = try composerFixture()
        let app = try launch(demo: false, connectedChat: true, composerGraph: true)
        XCTAssertTrue(app.staticTexts["Previous response"].waitForExistence(timeout: 20))
        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Agent hierarchy"].waitForExistence(timeout: 8))
        prepareClipboard()

        app.buttons["graph-message"].click()
        sendGraphDraft("Composer root from graph", to: "Orchestrator", in: app)
        _ = try await rootMessageInput(containing: "Composer root from graph")

        chooseGraphNode("Fixture Coordinator", in: app)
        sendGraphDraft("Composer to coordinator", to: "Fixture Coordinator", in: app)
        let coordinator = try await waitForComposerCall(method: "workspace-send", containing: "Composer to coordinator")
        try assertManagedRoute(coordinator, task: "coordinator", home: fixture.appendingPathComponent("Workspace"))

        chooseGraphNode("Nested Fixture Worker", in: app)
        let attachment = fixture.appendingPathComponent("For Nested Worker.txt")
        let bytes = Data("Exact bytes for the nested worker\n".utf8)
        let editor = composer("graph-composer", in: app)
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.click()
        paste(fileItem(attachment), in: app)
        XCTAssertTrue(app.buttons["Remove For Nested Worker.txt"].waitForExistence(timeout: 5))
        let screenshot = app.windows["Multplx"].sheets.firstMatch.screenshot().pngRepresentation
        let image = NSPasteboardItem()
        XCTAssertTrue(image.setData(screenshot, forType: .png))
        paste(image, in: app)
        XCTAssertTrue(app.buttons["Remove Pasted Image.png"].waitForExistence(timeout: 6))
        assertComposerAlignment("graph-composer", in: app, hasAttachments: true)
        captureComposer(app, named: "Graph draft addressed to the nested worker")
        app.buttons["Close details"].click()
        try requireDismissal(of: editor, message: "Cannot close an attachment draft")
        chooseGraphNode("Fixture Coordinator", in: app)
        try require(editor, timeout: 5, message: "Missing coordinator composer")
        XCTAssertFalse(app.buttons["Remove For Nested Worker.txt"].exists)
        XCTAssertFalse(app.buttons["Remove Pasted Image.png"].exists)
        app.buttons["Close details"].click()
        try requireDismissal(of: editor, message: "Cannot return to the attachment draft")
        chooseGraphNode("Nested Fixture Worker", in: app)
        try require(app.buttons["Remove For Nested Worker.txt"], timeout: 5, message: "File lost on reopen")
        XCTAssertTrue(app.buttons["Remove Pasted Image.png"].exists)
        editor.click()
        sendGraphDraft("Composer to nested worker", to: "Nested Fixture Worker", in: app)
        let nested = try await waitForComposerCall(method: "workspace-send", containing: "Composer to nested worker")
        try assertManagedRoute(nested, task: "nested", home: fixture.appendingPathComponent("Workspace/Coordinator Home"))
        let payload = try XCTUnwrap(nested["payload"] as? [String: Any])
        let text = try XCTUnwrap(payload["text"] as? String)
        let received = try await attachedFile(named: attachment.lastPathComponent, in: text)
        XCTAssertEqual(received, bytes)

        let copy = try await attachedFile(named: "Pasted Image.png", in: text)
        XCTAssertEqual(copy, screenshot)
        chooseGraphNode("Codex subagent", in: app)
        XCTAssertTrue(app.staticTexts["No direct message connection"].waitForExistence(timeout: 5))
        XCTAssertFalse(editor.exists)
        XCTAssertTrue(app.buttons["agent-tab-chat"].isSelected)
        app.buttons["Close details"].click()
        XCTAssertFalse(app.buttons["graph-message"].isEnabled)
    }

    @MainActor @objc
    func testWorkerChatCanSendDirectlyAndShowsAcceptedMessage() async throws {
        let fixture = try composerFixture()
        let app = try launch(demo: false, connectedChat: true, composerGraph: true)
        let owner = fixture.appendingPathComponent("Workspace/Coordinator Home")
        let chat = workerChatButton(taskKey: owner.path + "#task:nested", in: app)
        XCTAssertTrue(chat.waitForExistence(timeout: 20))
        chat.click()

        let editor = composer("worker-composer", in: app)
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        assertComposerAlignment("worker-composer", in: app)
        let firstLine = "Composer from worker chat"
        let secondLine = "Second line in the worker chat"
        let request = firstLine + "\n" + secondLine
        clickWorkerControl(editor, in: app)
        app.typeText(firstLine)
        pressReturn(app, shift: true)
        app.typeText(secondLine)
        XCTAssertEqual(editor.value as? String, request)
        assertComposerAlignment("worker-composer", in: app)
        pressReturn(app)

        let call = try await waitForComposerCall(method: "workspace-send", containing: request)
        try assertManagedRoute(call, task: "nested", home: owner)
        XCTAssertTrue(app.staticTexts[request].waitForExistence(timeout: 5))

        let edit = userMessage(request, in: app).buttons["chat-message-edit"]
        try require(edit, timeout: 5, message: "The delivered worker message did not offer Edit")
        clickWorkerControl(edit, in: app)
        let workerEdit = composer("chat-message-edit-draft", in: app)
        try require(workerEdit, timeout: 5, message: "The worker message editor did not open")
        workerEdit.click()
        app.typeKey("a", modifierFlags: .command)
        let edited = "Composer revised in worker chat"
        app.typeText(edited)
        XCTAssertEqual(workerEdit.value as? String, edited)
        app.buttons["chat-message-action-send"].click()
        let editCall = try await waitForComposerCall(method: "workspace-send", containing: edited)
        try assertManagedRoute(editCall, task: "nested", home: owner)
        try requireDismissal(of: workerEdit, message: "The worker editor did not close after delivery")
        try require(userMessage(edited, in: app), timeout: 5, message: "The edited worker message did not appear")
        try require(userMessage(request, in: app), timeout: 5, message: "The original worker message disappeared")
    }

    @MainActor @objc
    func testDeclineAndAnswerWithoutSendingAnotherChatTurn() async throws {
        let app = try launch(demo: false, connectedChat: true)
        let window = app.windows["Multplx"]
        try require(window.staticTexts["Previous response"], timeout: 20, message: "Missing connected chat")
        let before = try await composerCalls().count
        let editor = composer("chat-composer", in: app)
        editor.click()
        editor.typeText("Review fixture prompts")
        window.buttons["chat-composer-send"].click()
        let decline = window.buttons["Decline"]
        try require(decline, timeout: 8, message: "Missing command approval")
        XCTAssertTrue(window.buttons["Approve Once"].isHittable)
        decline.click()
        let submit = window.buttons["Send Answers"]
        try require(submit, timeout: 8, message: "Missing provider question")
        XCTAssertFalse(submit.isEnabled)
        let choice = window.buttons["Use report"]
        try require(choice, timeout: 5, message: "Missing provider choice")
        choice.click()
        XCTAssertTrue(submit.isEnabled)
        captureComposer(app, named: "Provider question · selected answer")
        submit.click()
        try requireDismissal(of: submit, message: "Answered prompt did not close")
        let calls = try await composerCalls().dropFirst(before)
        let replies = calls.compactMap { entry -> [String: Any]? in
            guard entry["method"] as? String == "reply" else { return nil }
            return entry["request"] as? [String: Any]
        }
        XCTAssertEqual(replies.count, 2)
        XCTAssertEqual(replies.first?["id"] as? Int, 19)
        let first = try XCTUnwrap(replies.first?["result"] as? [String: Any])
        XCTAssertEqual(first["decision"] as? String, "decline")
        XCTAssertEqual(replies.last?["id"] as? Int, 20)
        let second = try XCTUnwrap(replies.last?["result"] as? [String: Any])
        let answers = try XCTUnwrap(second["answers"] as? [String: [String: [String]]])
        XCTAssertEqual(answers["answer"]?["answers"], ["Use report"])
        XCTAssertEqual(calls.filter { $0["method"] as? String == "turn/start" }.count, 1)
    }

    @MainActor @objc
    func testGraphAnswerRoutesToPrimaryAndReviewRestoresTheAgentDraft() async throws {
        _ = try await fixtureResponse("large-history/1", method: "POST")
        addTeardownBlock { @MainActor in _ = try await self.fixtureResponse("large-history/0", method: "POST") }
        let app = try launch(demo: false, connectedChat: true, composerGraph: true,
                             extraEnvironment: ["MX_TEST_HOLD_GRAPH_ANSWER": "1"])
        let window = app.windows["Multplx"]
        try require(window.staticTexts["Previous response"], timeout: 20, message: "Missing connected chat")
        let home = try composerFixture().appendingPathComponent("Workspace")
        let before = try await composerCalls().count
        window.buttons["workspace-tab-agents"].click()
        try require(window.staticTexts["Agent hierarchy"], timeout: 8, message: "Missing graph")
        chooseGraphNode("Fixture Coordinator", in: app)
        window.buttons["agent-tab-tasks"].click()
        let answer = window.buttons["Send answer"]
        try require(answer, timeout: 6, message: "No inline question")
        XCTAssertFalse(answer.isEnabled)
        let field = composer("agent-answer", in: app)
        field.click()
        field.typeText("Use the signed report")
        XCTAssertTrue(answer.isEnabled)
        answer.click()
        _ = try await waitForComposerCall(method: "turn/start", containing: "My reply concerns Task coordinator")
        // The provider has the answer, but hasn't acknowledged it yet. Recreating
        // the Tasks tab must not allow an edit or a second submission.
        window.buttons["agent-tab-details"].click()
        try requireDismissal(of: field, message: "The answer editor remained on Details")
        window.buttons["agent-tab-tasks"].click()
        try require(field, timeout: 4, message: "The pending answer disappeared")
        XCTAssertEqual(field.value as? String, "Use the signed report")
        XCTAssertFalse(field.isEnabled)
        XCTAssertFalse(answer.isEnabled)
        captureComposer(app, named: "Pending answer on return to Tasks")
        _ = try await fixtureResponse("activity/graph-answer", method: "POST")
        try requireDismissal(of: answer, message: "Question was not marked submitted")
        let calls = try await composerCalls().dropFirst(before).filter {
            ["turn/start", "workspace-send"].contains($0["method"] as? String ?? "")
        }
        XCTAssertEqual(calls.count, 1)
        let request = try XCTUnwrap(calls.first?["request"] as? [String: Any])
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        let inputs = try XCTUnwrap(params["input"] as? [[String: Any]])
        let text = try XCTUnwrap(inputs.first?["text"] as? String)
        XCTAssertTrue(text.contains("Task coordinator, owning home \(home.path), decision fixture-answer, brief 3"))
        XCTAssertTrue(text.contains("My answer: Use the signed report"))
        captureComposer(app, named: "Graph · answer forwarded to orchestrator")
        window.buttons["Close details"].click()
        try requireDismissal(of: window.sheets.firstMatch)

        // The fixture raises a primary approval request while the user is working
        // with a coordinator. Reviewing it must not send or discard that draft.
        window.buttons["workspace-tab-chat"].click()
        let coordinator = workerChatButton(taskKey: home.path + "#task:coordinator", in: app)
        try require(coordinator, timeout: 5, message: "Missing coordinator")
        coordinator.click()
        let editor = composer("worker-composer", in: app)
        try require(editor, timeout: 5, message: "Missing coordinator editor")
        clickWorkerControl(editor, in: app)
        let draft = "Keep for the coordinator"
        app.typeText(draft)
        let review = window.buttons["Review orchestrator"]
        try require(review, timeout: 5, message: "Missing pending approval link")
        review.click()
        let resume = window.buttons["Return to agent draft"]
        try require(resume, timeout: 5, message: "No route back to the draft")
        XCTAssertFalse(editor.exists)
        resume.click()
        try require(editor, timeout: 5, message: "Did not restore coordinator editor")
        XCTAssertEqual(editor.value as? String, draft)
        XCTAssertEqual(window.buttons["worker-composer-send"].label, "Send to Fixture Coordinator")
        window.buttons["Done"].click()
        try require(resume, timeout: 5, message: "Done discarded the draft")
        let delivery = try await composerCall(method: "workspace-send", containing: draft)
        XCTAssertNil(delivery)
    }

    @MainActor @objc
    func testGraphKeepsDraftWhenSelectedAgentRouteChanges() async throws {
        let app = try launch(demo: false, connectedChat: true, composerGraph: true)
        addTeardownBlock { @MainActor in _ = try await self.fixtureResponse("attempt/1", method: "POST") }
        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Agent hierarchy"].waitForExistence(timeout: 20))
        chooseGraphNode("Nested Fixture Worker", in: app)
        let editor = composer("graph-composer", in: app)
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.click()
        let draft = "Composer must keep stale draft"
        editor.typeText(draft)

        _ = try await fixtureResponse("attempt/2", method: "POST")
        let send = app.buttons["graph-composer-send"]
        if send.isEnabled { send.click() }
        let blocked = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == false"), object: send)
        XCTAssertEqual(XCTWaiter.wait(for: [blocked], timeout: 8), .completed)
        XCTAssertEqual(editor.value as? String, draft)
        let recipient = composer("graph-message-recipient", in: app)
        XCTAssertEqual(recipient.value as? String ?? recipient.label, "To Nested Fixture Worker")
        let delivered = try await composerCall(method: "workspace-send", containing: draft)
        XCTAssertNil(delivered)
        let misdirected = try await composerCall(method: "turn/start", containing: draft)
        XCTAssertNil(misdirected)
        app.buttons["Close details"].click()
        try requireDismissal(of: editor, message: "The stale draft could not be closed")
        chooseGraphNode("Fixture Coordinator", in: app)
        try require(editor, timeout: 5, message: "No coordinator composer")
        XCTAssertEqual(editor.value as? String, "")
        app.buttons["Close details"].click()
        try requireDismissal(of: editor)
        chooseGraphNode("Nested Fixture Worker", in: app)
        try require(editor, timeout: 5, message: "Could not recover the original draft")
        XCTAssertEqual(editor.value as? String, draft)
        XCTAssertFalse(send.isEnabled)
    }

    @MainActor
    private func sendGraphDraft(_ text: String, to recipient: String, in app: XCUIApplication) {
        let label = composer("graph-message-recipient", in: app)
        XCTAssertTrue(label.waitForExistence(timeout: 5))
        XCTAssertEqual(label.value as? String ?? label.label, "To " + recipient)
        let editor = composer("graph-composer", in: app)
        XCTAssertTrue(editor.exists)
        app.typeText(text)
        XCTAssertEqual(editor.value as? String, text)
        pressReturn(app)
        let sent = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == ''"), object: editor)
        XCTAssertEqual(XCTWaiter.wait(for: [sent], timeout: 8), .completed)
        XCTAssertTrue(label.exists)
        app.buttons["Close details"].click()
        XCTAssertTrue(label.waitForNonExistence(timeout: 5))
    }

    @MainActor
    private func chooseGraphNode(_ name: String, in app: XCUIApplication) {
        let button = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name + ",")).firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.click()
    }

    @MainActor
    private func composer(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    @MainActor
    private func workerChatButton(taskKey: String, in app: XCUIApplication) -> XCUIElement {
        // Pass the path-qualified task key as a literal identifier to XCTest.
        app.buttons.matching(NSPredicate(format: "identifier == %@", "worker-chat-" + taskKey)).firstMatch
    }

    @MainActor
    private func userMessage(_ text: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "chat-message-user")
            .containing(.staticText, identifier: text).firstMatch
    }

    @MainActor
    private func assertComposerAlignment(_ identifier: String, in app: XCUIApplication, hasAttachments: Bool = false) {
        let attach = app.buttons[identifier + "-attach"]
        let send = app.buttons[identifier + "-send"]
        let editor = composer(identifier, in: app)
        XCTAssertTrue(attach.exists && send.exists && editor.exists)
        XCTAssertEqual(attach.frame.midY, send.frame.midY, accuracy: 1)
        if identifier == "chat-composer" {
            let context = composer("chat-session-context", in: app)
            let model = app.buttons["chat-session-model"]
            let effort = app.buttons["chat-session-effort"]
            XCTAssertTrue(context.exists && model.exists && effort.exists)
            XCTAssertLessThanOrEqual(editor.frame.maxY, attach.frame.minY)
            XCTAssertLessThan(attach.frame.minX, editor.frame.minX)
            XCTAssertLessThan(attach.frame.maxX, context.frame.minX)
            XCTAssertLessThanOrEqual(context.frame.maxX, model.frame.minX)
            XCTAssertLessThanOrEqual(model.frame.maxX, effort.frame.minX)
            XCTAssertLessThanOrEqual(effort.frame.maxX, send.frame.minX)
            XCTAssertEqual(model.frame.midY, send.frame.midY, accuracy: 2)
            XCTAssertEqual(effort.frame.midY, send.frame.midY, accuracy: 2)
        } else {
            XCTAssertEqual(attach.frame.minY, editor.frame.minY, accuracy: 1)
            XCTAssertLessThan(attach.frame.maxX, editor.frame.minX)
            XCTAssertLessThan(editor.frame.maxX, send.frame.minX)
        }
        if hasAttachments {
            let chips = composer("draft-attachments", in: app)
            XCTAssertTrue(chips.exists)
            XCTAssertEqual(chips.frame.minX, editor.frame.minX, accuracy: 1)
            XCTAssertLessThan(chips.frame.maxY, editor.frame.minY)
        }
    }

    @MainActor
    private func require(_ element: XCUIElement, timeout: TimeInterval, message: String) throws {
        _ = try XCTUnwrap(element.waitForExistence(timeout: timeout) ? element : nil, message)
    }

    @MainActor
    private func pressReturn(_ app: XCUIApplication, shift: Bool = false) {
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: shift ? .shift : [])
    }

    @MainActor
    private func captureComposer(_ app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func prepareClipboard() {
        let board = NSPasteboard.general
        let original = (board.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type.rawValue, $0) } }
        }
        addTeardownBlock { @MainActor in
            board.clearContents()
            board.writeObjects(original.map { representations in
                let item = NSPasteboardItem()
                for (type, data) in representations { item.setData(data, forType: .init(type)) }
                return item
            })
        }
    }

    @MainActor
    private func paste(_ object: NSPasteboardWriting, in app: XCUIApplication) {
        NSPasteboard.general.clearContents()
        XCTAssertTrue(NSPasteboard.general.writeObjects([object]))
        app.typeKey("v", modifierFlags: .command)
    }

    private func fileItem(_ url: URL) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        return item
    }

    private func composerImagePNG() throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 16, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                               space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.24, green: 0.63, blue: 0.37, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 8))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func composerFixture() throws -> URL {
        let path = try XCTUnwrap(Bundle(for: MultplxUITests.self).object(forInfoDictionaryKey: "MultplxFixturePath") as? String)
        return URL(fileURLWithPath: path).appendingPathComponent("chat", isDirectory: true)
    }

    private func composerCalls() async throws -> [[String: Any]] {
        let log = String(decoding: try await fixtureResponse("calls"), as: UTF8.self)
        return log.split(separator: "\n").compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
        }
    }

    private func codexSettingsUpdates() async throws -> [[String: Any]] {
        try await composerCalls().compactMap { call in
            guard call["method"] as? String == "thread/settings/update",
                  let request = call["request"] as? [String: Any],
                  let params = request["params"] as? [String: Any], params["effort"] != nil else { return nil }
            return params
        }
    }

    private func codexPermissionUpdates() async throws -> [[String: Any]] {
        try await composerCalls().compactMap { call in
            guard call["method"] as? String == "thread/settings/update",
                  let request = call["request"] as? [String: Any],
                  let params = request["params"] as? [String: Any], params["permissions"] != nil else { return nil }
            return params
        }
    }

    @MainActor
    private func requireDismissal(of element: XCUIElement, message: String = "The settings picker did not dismiss after Apply",
                                  file: StaticString = #filePath, line: UInt = #line) throws {
        _ = try XCTUnwrap(element.waitForNonExistence(timeout: 5) ? true : nil, message, file: file, line: line)
    }

    private func composerCall(method: String, containing text: String) async throws -> [String: Any]? {
        try await composerCalls().last { call in
            guard call["method"] as? String == method else { return false }
            if let command = call["command"] as? String { return command == text }
            if let payload = call["payload"] as? [String: Any] {
                if method == "workspace-console", let route = payload["route"] as? [String: Any] {
                    return route["attempt"] as? String == text
                }
                return (payload["text"] as? String)?.hasPrefix(text) == true
            }
            let request = call["request"] as? [String: Any]
            let params = request?["params"] as? [String: Any]
            let inputs = params?["input"] as? [[String: Any]]
            return (inputs?.first?["text"] as? String)?.hasPrefix(text) == true
        }
    }

    private func rootMessageInput(containing text: String) async throws -> [[String: Any]] {
        let call = try await waitForComposerCall(method: "turn/start", containing: text)
        let envelope = try XCTUnwrap(call["request"] as? [String: Any])
        let params = try XCTUnwrap(envelope["params"] as? [String: Any])
        XCTAssertEqual(params["threadId"] as? String, "7591f52a-4782-436e-b841-2c353913a0c3")
        return try XCTUnwrap(params["input"] as? [[String: Any]])
    }

    private func waitForComposerCall(method: String, containing text: String) async throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(10)
        repeat {
            if let call = try await composerCall(method: method, containing: text) { return call }
            try await Task.sleep(for: .milliseconds(100))
        } while Date() < deadline
        return try XCTUnwrap(nil as [String: Any]?, "The fixture did not record \(method) for \(text)")
    }

    private func assertManagedRoute(_ call: [String: Any], task: String, home: URL) throws {
        let payload = try XCTUnwrap(call["payload"] as? [String: Any])
        let route = try XCTUnwrap(payload["route"] as? [String: Any])
        XCTAssertEqual(route["task"] as? String, task)
        XCTAssertEqual(route["owner_home"] as? String, home.path)
        XCTAssertEqual(route["owner_state"] as? String, home.appendingPathComponent("state").path)
        XCTAssertEqual(route["attempt"] as? String, "attempt-" + task)
        XCTAssertEqual(route["generation"] as? Int, 1)
        XCTAssertEqual(route["revision"] as? Int, 3)
        XCTAssertEqual(route["endpoint"] as? String, "session:mx-" + task)
    }

    private func attachedFile(named name: String, in input: String) async throws -> Data {
        let reference = try XCTUnwrap(input.split(separator: "\n").first { $0.contains(name) })
        let start = try XCTUnwrap(reference.firstIndex(of: "\""))
        let path = try JSONDecoder().decode(String.self, from: Data(reference[start...].utf8))
        XCTAssertEqual(URL(fileURLWithPath: path).lastPathComponent, name)
        return try await fixtureResponse("attachment", query: [.init(name: "path", value: path)])
    }

    private func attachmentManifest(in input: String) throws -> Data {
        let marker = try XCTUnwrap(input.range(of: "Attached in Multplx [mx-attachments-v1:"))
        let end = try XCTUnwrap(input[marker.upperBound...].firstIndex(of: "]"))
        let manifest = try XCTUnwrap(Data(base64Encoded: String(input[marker.upperBound..<end])))
        let object = try JSONSerialization.jsonObject(with: manifest)
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}
