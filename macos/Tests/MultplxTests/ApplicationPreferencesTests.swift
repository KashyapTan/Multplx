import Foundation
import SwiftUI
import Testing
@testable import Multplx

/// Exercise the actual settings envelope and host cursor without a provider,
/// process launch, system notifications, or persistent preferences.
private actor ApplicationPeer: NativeHostTransport {
    private var cursor = 1
    private var revision = 0
    private var values: [String: Any] = [:]
    private var signal: (@Sendable (NativeHostChange) -> Void)?
    private var proposal = true
    private var main = AgentFixture.target("main")
    private var validation: String?
    func advanceTurn(_ turn: String?, validation: String? = nil) {
        main = AgentFixture.target("main", turn: turn)
        self.validation = validation
        cursor += 1
    }
    private var rejectedReads = 0
    func rejectReads(_ count: Int) { rejectedReads = count }

    private var overtakeDecision = false
    private var continuousEvents = false
    private(set) var overtakenSnapshots = 0
    func streamEvents(_ enabled: Bool) { continuousEvents = enabled }
    private var holdNewerSnapshot = false
    private var newerSnapshot: CheckedContinuation<Void, Never>?
    private var auditOverride: String?
    var awaitingProjection: Bool { newerSnapshot != nil }

    func interruptConfirmation() { overtakeDecision = true }
    func reportOutcome(_ status: String) { auditOverride = status }
    func releaseProjection() {
        holdNewerSnapshot = false
        newerSnapshot?.resume()
        newerSnapshot = nil
    }

    private var denyNext = false
    func failNextDecision() { denyNext = true }
    private(set) var decisions = [Bool]()
    private var pendingRequest: [String: Any] = [
        "operation": "set", "summary": "Change indicator", "arguments": ["menu_bar.attention": false]
    ]

    func prepare(_ operation: String, arguments: ApplicationValues) throws {
        let fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(arguments))
        pendingRequest = ["operation": operation, "arguments": fields]
    }

    private var approved = false
    private(set) var actions: [String] = []
    private(set) var edits: [Set<String>] = []
    private var holdRead = false
    private var resumeRead: CheckedContinuation<Void, Never>?
    var reading: Bool { resumeRead != nil }

    func change(_ fields: ApplicationValues, hold: Bool = false) {
        holdRead = hold
        for (key, value) in fields { values[key] = value.scalar }
        revision += 1
        cursor += 1
        signal?(.changed(owner: "owner", cursor: UInt64(cursor)))
    }

    func release() {
        holdRead = false
        resumeRead?.resume()
        resumeRead = nil
    }

    func exchange(_ data: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        signal = observe
        let envelope = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let op = try #require(envelope["op"] as? String)
        func reply(_ type: String, _ fields: [String: Any]) throws -> Data {
            var contents = fields
            contents["id"] = id
            contents["type"] = type
            contents["v"] = 1
            return try JSONSerialization.data(withJSONObject: contents)
        }
        if op == "hello" || op == "snapshot" {
            var native = AgentFixture.snapshot()
            native.agents[0] = NativeAgent(target: main, name: "Main", role: "orchestrator", provider: "codex",
                                           state: main.turnID == nil ? "idle" : "busy")
            var snapshot = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(native)) as? [String: Any])
            snapshot["cursor"] = cursor
            snapshot["application_revision"] = revision
            snapshot["inbox_counts"] = ["questions": 0, "approvals": proposal ? 1 : 0, "unread_results": 0]
            if !proposal && (overtakeDecision || continuousEvents) {
                // Capture the saved receipt's projection, then signal a newer
                // unrelated event before returning it to NativeHostStore.
                holdNewerSnapshot = overtakeDecision
                overtakeDecision = false
                overtakenSnapshots += 1
                cursor += 1
                observe(.changed(owner: "owner", cursor: UInt64(cursor)))
                await MainActor.run {}
            } else if holdNewerSnapshot {
                await withCheckedContinuation { newerSnapshot = $0 }
            }
            return try reply("snapshot", ["snapshot": snapshot])
        }
        if op == "read_events" {
            let action = NativeApplicationAction(id: "proposal", actor: "Agent main",
                                                 operation: pendingRequest["operation"] as? String ?? "",
                                                 targetName: "Details", validation: validation, conversationID: "leaf", requesterID: "main")
            let event = NativeEvent(id: "app-proposal", origin: AgentFixture.target("leaf"),
                                    target: proposal ? main : nil, category: "permission",
                                    kind: "application", status: proposal ? "pending" : (approved ? "applied" : "denied"),
                                    text: "Review a proposed change", actor: "agent", actorID: "main",
                                    correlationID: "proposal", applicationAction: action)
            let events = try JSONSerialization.jsonObject(with: JSONEncoder().encode([event]))
            return try reply("events", ["page": ["home_id": "home-main", "owner_id": "owner", "cursor": cursor,
                "counts": ["questions": 0, "approvals": proposal ? 1 : 0, "unread_results": 0], "events": events]])
        }
        try #require(op == "settings")
        let action = try #require(envelope["action"] as? [String: Any])
        try #require(action["kind"] as? String == "application")
        let request = try #require(action["request"] as? [String: Any])
        let operation = try #require(request["action"] as? String)
        actions.append(operation)
        switch operation {
        case "register":
            let fields = try #require(request["schema"] as? [String: Any])
            let imported = try #require(request["values"] as? [String: Any])
            #expect(Set(imported.keys) == Set(fields.keys))
            #expect(imported["chat.text_size"] as? Int == 17)
            values = imported.merging(values) { _, saved in saved }
            values["application.worker_access"] = false
            values["application.worker_mcp_proposals"] = false
            values["application.cli_access"] = false
        case "read":
            if rejectedReads > 0 {
                // A background turn invalidates the exact settings target.
                // NativeHostStore projects that change before throwing, so
                // the observer runs while the application read is still busy.
                rejectedReads -= 1
                advanceTurn("background-\(cursor)")
                observe(.changed(owner: "owner", cursor: UInt64(cursor)))
                return try reply("error", ["code": "stale_target", "message": "Workspace changed."])
            }
            if holdRead { await withCheckedContinuation { resumeRead = $0 } }
            let pending: [[String: Any]] = proposal ? [
                pendingRequest.merging(["id": "proposal", "actor": "Agent main", "conversation_id": "leaf", "requester_id": "main"]) { _, value in value }
            ] : []
            var history = [[String: Any]]()
            if !proposal, approved || decisions.last == false, auditOverride != "missing" {
                var entry: [String: Any] = [
                    "id": "proposal", "actor": "Agent main", "operation": pendingRequest["operation"] as? String ?? "",
                    "time_ms": 123, "status": auditOverride ?? (approved ? "applied" : "denied"), "undoable": approved
                ]
                if approved {
                    entry["before"] = ["menu_bar.attention": true]
                    entry["after"] = ["menu_bar.attention": false]
                }
                if auditOverride == "replaced" || auditOverride == "differentOperation" {
                    entry["status"] = "applied"
                    if auditOverride == "differentOperation" { entry["operation"] = "add_mcp" }
                }
                history.append(entry)
            }
            let state: [String: Any] = ["revision": revision, "values": values, "pending": pending, "history": history]
            return try reply("settings", ["value": state])
        case "set":
            #expect(request["revision"] as? Int == revision)
            let update = try #require(request["values"] as? [String: Any])
            edits.append(Set(update.keys))
            values.merge(update) { _, new in new }
        case "decide":
            let destination = try #require(envelope["target"])
            let target = try JSONDecoder().decode(NativeTarget.self, from: JSONSerialization.data(withJSONObject: destination))
            #expect(target == main)
            try #require(proposal && request["id"] as? String == "proposal")
            if denyNext {
                denyNext = false
                return try reply("error", ["code": "invalid_state", "message": "Finish the active work first."])
            }
            proposal = false
            if auditOverride == "replaced" { main = AgentFixture.target("main", execution: "replacement") }
            approved = try #require(request["allow"] as? Bool)
            decisions.append(approved)
            values["menu_bar.attention"] = !approved
        case "undo":
            try #require(approved && request["id"] as? String == "proposal")
            #expect(request["revision"] as? Int == revision)
            approved = false
            values["menu_bar.attention"] = true
        default: throw NativeHostError.invalidFrame
        }
        revision += 1
        cursor += 1
        return try reply("receipt", ["cursor": cursor, "status": "saved", "message": "Saved"])
    }
}

@MainActor
struct ApplicationPreferencesTests {
    @Test func typedCatalogIncludesEveryWidgetAndNoPrivateData() throws {
        let name = "ApplicationPreferencesTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("fixture-private", forKey: "personalInstructions")
        defaults.set("fixture-private", forKey: "chatReadingWidth")
        defaults.set(90, forKey: "chatTextSize")
        var snapshot = AgentFixture.snapshot()
        let catalog = MacPreferenceCatalog(snapshot)
        let values = catalog.values(defaults)
        #expect(values.count == MacPreference.allCases.count + WidgetKind.allCases.count * WidgetField.allCases.count + 3)
        #expect(values["chat.text_size"] == .integer(ChatLayout.textSizes.upperBound))
        #expect(values["chat.reading_width"] == .string("comfortable"))
        #expect(catalog.schema["notifications.enabled"]?.sensitive == true)
        #expect(catalog.schema["notifications.sounds"]?.sensitive == true)
        #expect(values["notifications.sounds"] == .boolean(true))
        #expect(catalog.schema["updates.automatic"]?.sensitive == true)
        #expect(values["updates.automatic"] == .boolean(true))
        defaults.set(false, forKey: MacPreference.automaticUpdateChecks.rawValue)
        #expect(catalog.values(defaults)["updates.automatic"] == .boolean(false))
        #expect(values["application.worker_access"] == nil)
        #expect(values["application.worker_mcp_proposals"] == nil)
        #expect(values["application.cli_access"] == nil)
        #expect(catalog.schema["widgets.review_groups.enabled"]?.scope == "workspace")
        #expect(catalog.schema["chat.text_size"]?.validated(.integer(25)) == nil)
        #expect(catalog.schema["appearance.theme"]?.validated(.string("unknown")) == nil)
        #expect(catalog.schema["workspace.zoom"]?.validated(.integer(91)) == nil)
        #expect(catalog.schema["widgets.tasks.width"]?.validated(.integer(480)) == .number(480))
        #expect(try catalog.validated(values) == values)
        let payload = try JSONEncoder().encode(ApplicationRequest(action: "register", schema: catalog.schema, values: values))
        #expect(!String(decoding: payload, as: UTF8.self).contains("fixture-private"))
        #expect(payload.count < 128 * 1024)
        snapshot.agents.removeLast()
        #expect(!catalog.matches(snapshot))
    }

    @Test func chatPanelWidthsKeepSeparateBoundedPreferencesAndAllowAutomaticSizing() async throws {
        let name = "ApplicationPreferencesTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let catalog = MacPreferenceCatalog(AgentFixture.snapshot())
        let task = "chat.task_rail_width", side = "chat.side_chat_width"
        let initial = catalog.values(defaults)
        for key in [task, side] {
            #expect(initial[key] == .integer(0))
            #expect(catalog.schema[key]?.validated(.integer(-1)) == nil)
            #expect(catalog.schema[key]?.validated(.integer(32769)) == nil)
            #expect(catalog.schema[key]?.validated(.string("400")) == nil)
        }
        defaults.set(308.0, forKey: "agentTaskRailWidth")
        defaults.set(418.0, forKey: "agentSideChatWidth")
        let saved = try catalog.validated(catalog.values(defaults))
        #expect(saved[task] == .integer(308))
        #expect(saved[side] == .integer(418))

        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let host = NativeHostStore(home: home, transport: ApplicationPeer())
        let workspace = Workspace(demo: true, host: host, welcomeDefaults: defaults)
        await catalog.apply([side: .integer(0)], workspace: workspace)
        #expect(defaults.integer(forKey: MacPreference.agentTaskRailWidth.rawValue) == 308)
        #expect(defaults.integer(forKey: MacPreference.agentSideChatWidth.rawValue) == 0)
        #expect(catalog.values(defaults)[side] == .integer(0))
    }

    @Test func retiredToolsAreIgnoredInOldDefaultsAndHostValues() throws {
        let name = "ApplicationPreferencesTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let snapshot = AgentFixture.snapshot()
        let catalog = MacPreferenceCatalog(snapshot)
        let retired: ApplicationValues = [
            "toolbar.terminal": .boolean(true), "toolbar.browser": .boolean(true),
            "browser.private_chat_links": .boolean(true), "terminal.text_size": .integer(15)
        ]
        let retained: ApplicationValues = ["chat.text_size": .integer(19), "workspace.zoom": .integer(110)]
        let previous = retained.merging(retired) { _, old in old }
        defaults.set(try JSONEncoder().encode(previous), forKey: "application.baseline.v1." + snapshot.homeID)
        defaults.set(true, forKey: "showTerminalShortcut")
        defaults.set(true, forKey: "showBrowserShortcut")
        defaults.set(true, forKey: "privateChatLinks")
        defaults.set(15, forKey: "consoleFontSize")
        defaults.set(18, forKey: "chatTextSize")
        let current = catalog.values(defaults)
        #expect(catalog.acknowledged(defaults) == retained)
        #expect(current["chat.text_size"] == .integer(18))
        #expect(try catalog.validated(current.merging(retired) { _, old in old }) == current)
        for key in retired.keys {
            #expect(catalog.schema[key] == nil)
            #expect(current[key] == nil)
        }
    }

    @Test func anotherRootInvalidatesReviewCatalogEvenWithIdenticalWorkersAndRevision() {
        var snapshot = AgentFixture.snapshot()
        let catalog = MacPreferenceCatalog(snapshot)
        let next = NativeTarget(homeID: snapshot.homeID, ownerID: snapshot.ownerID, epoch: 1,
                                conversationID: "new-root", taskID: "main", attemptID: "again", generation: 1,
                                revision: 1, executionID: "idle", sessionID: nil, turnID: nil)
        snapshot.agents[0] = NativeAgent(target: next, name: "New", role: "orchestrator", provider: "codex", state: "idle")
        #expect(catalog.chats == MacPreferenceCatalog.conversations(snapshot))
        #expect(!catalog.matches(snapshot))
    }

    @Test func synchronizesBothDirectionsWithoutEchoOrLosingConcurrentEdits() async throws {
        let name = "ApplicationPreferencesTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(17, forKey: "chatTextSize")
        let peer = ApplicationPeer()
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), transport: peer)
        let workspace = Workspace(demo: true, host: host, welcomeDefaults: defaults)
        let model = workspace.application
        model.bind(workspace)
        await host.refresh()
        try await waitForSettings { model.current }
        #expect(await peer.actions == ["register", "read"])
        #expect(model.pendingCount == 1)
        let proposal = try #require(model.state?.pending.first)
        model.decide(proposal, allow: true)
        try await waitForSettings { model.current && model.pendingCount == 0 && !model.menuBarAttention }
        #expect(!defaults.bool(forKey: "menuBarAttention"))
        let undo = try #require(model.state?.history.first)
        #expect(undo.before?["menu_bar.attention"] == .boolean(true))
        model.undo(undo)
        try await waitForSettings { model.current && model.menuBarAttention }
        model.decide(proposal, allow: true)
        #expect(!model.busy)
        model.access("application.worker_access", enabled: true)
        try await waitForSettings { model.current && model.state?.values["application.worker_access"] == .boolean(true) }
        await peer.change(["appearance.theme": .string("black"), "graph.pause_orbits": .boolean(true),
                           "chat.text_size": .integer(19), "workspace.zoom": .integer(110),
                           "widgets.projects.enabled": .boolean(true), "widgets.projects.width": .integer(347)], hold: true)
        for _ in 0..<100 {
            if await peer.reading { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await peer.reading)
        defaults.set(18, forKey: "chatTextSize")
        await peer.release()
        try await waitForSettings { model.current && model.state?.values["chat.text_size"] == .integer(18) }
        #expect(defaults.string(forKey: "workspaceTheme") == "black")
        #expect(defaults.bool(forKey: "orbitReduceMotion"))
        #expect(workspace.zoom.percent == 110)
        let key = WidgetPreferences.key("home-main")
        let layout = WidgetLayout(data: try #require(defaults.data(forKey: key)))
        #expect(layout[.projects].enabled && layout[.projects].placement.width == 347)
        #expect(await peer.edits == [["application.worker_access"], ["chat.text_size"]])
        defaults.set(15, forKey: "consoleFontSize")
        defaults.set("compact", forKey: "chatReadingWidth")
        try await waitForSettings { model.current && model.state?.values["chat.reading_width"] == .string("compact") }
        #expect(await peer.edits == [["application.worker_access"], ["chat.text_size"], ["chat.reading_width"]])
    }

    @Test func proposalRowsKeepPathsSeparateAndShowEffectiveValue() {
        let rows = ApplicationFields.rows(.object(["path": .string("/fixture/path"),
                                                   "values": .object(["appearance.theme": .string("black")])]),
                                          previous: ["appearance.theme": .string("orbit")])
        #expect(rows.first?.path == true)
        #expect(rows.last?.text == "\"orbit\" → \"black\"")
    }
}

extension ApplicationPreferencesTests {
    @Test func settingsHandoffsMatchHostAndControlsUseTypedKeys() throws {
        let mac = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let host = mac.deletingLastPathComponent().appending(path: "crates/multplx-host/src/host/application/operations.rs")
        let source = try String(contentsOf: host, encoding: .utf8)
        let sectionArray = try #require(source.components(separatedBy: "const SECTIONS:").dropFirst().first?
            .components(separatedBy: "];").first)
        let sections = Set(sectionArray.split(separator: "\"").enumerated().compactMap {
            $0.offset.isMultiple(of: 2) ? nil : String($0.element)
        })
        #expect(Set(SetupSection.allCases).subtracting(SetupSection.handoffSections) == [.secrets])
        #expect(sections == Set(SetupSection.handoffSections.map { String(describing: $0) }))
        for section in SetupSection.handoffSections {
            let proposal = ApplicationState.Proposal(id: "id", actor: "main", operation: "open_settings", summary: nil,
                                                     arguments: ["section": .string(String(describing: section))])
            #expect(ApplicationHandoff(proposal, github: nil) == .section(section))
        }
        let directory = mac.appending(path: "Sources/Multplx")
        for file in try FileManager.default.contentsOfDirectory(atPath: directory.path) where file.hasSuffix(".swift") {
            let code = try String(contentsOf: directory.appending(path: file), encoding: .utf8)
            for line in code.components(separatedBy: "\n") where line.contains("@AppStorage(") {
                #expect(line.contains("@AppStorage(MacPreference."),
                        "Register public control keys through MacPreference before binding them in \(file).")
            }
        }
    }

    @Test func nativeHandoffRejectsUnknownDestinationsAndMissingIdentity() {
        func handoff(_ operation: String, _ fields: ApplicationValues = [:]) -> ApplicationHandoff? {
            ApplicationHandoff(.init(id: "id", actor: "main", operation: operation, summary: nil,
                                     arguments: fields), github: nil)
        }
        #expect(handoff("open_tool", ["tool": .string("github")]) == .section(.github))
        for retired in ["terminal", "browser"] {
            #expect(handoff("open_tool", ["tool": .string(retired)]) == .unavailable)
            #expect(handoff("open_settings", ["section": .string(retired)]) == .unavailable)
        }
        #expect(handoff("open_tool", ["tool": .string("preferences")]) == .unavailable)
        #expect(handoff("open_settings", ["section": .string("unknown")]) == .unavailable)
        #expect(handoff("open_settings", ["section": .string("secrets")]) == .unavailable)
        #expect(handoff("set_background", ["enabled": .string("true")]) == .unavailable)
        #expect(handoff("set_background", ["enabled": .boolean(true)]) == .background(true))
        #expect(handoff("recenter_graph") == .recenter)
        #expect(handoff("restore_menu_bar") == .restoreMenuBar)
        #expect(handoff("github_sign_in") == .githubSignIn)
        #expect(handoff("github_disconnect") == .unavailable)
        #expect(handoff("github_refresh_access") == .unavailable)
        #expect(handoff("edit_personal_instructions") == .unavailable)
        #expect(handoff("export_diagnostics") == .exportDiagnostics)
        #expect(handoff("choose_app_update") == .chooseUpdate)
        #expect(handoff("inspect_legacy") == .inspectLegacy)
        #expect(handoff("review_history") == .unavailable)
        #expect(handoff("review_connection", ["provider": .string("codex")]) == .connection(.codex))
        #expect(handoff("review_session", ["conversation_id": .string("unavailable")]) == .unavailable)
        let session = ApplicationState.Proposal(id: "test", actor: "main", operation: "review_session",
                                                summary: nil, arguments: ["conversation_id": .string("leaf")])
        #expect(ApplicationHandoff(session, github: nil, snapshot: AgentFixture.snapshot()) == .session(AgentFixture.target("leaf")))
        #expect(handoff("set_preferences") == nil)
    }
}

extension ApplicationPreferencesTests {
    @Test func deniedAlertRequestRestoresEffectiveValueWithoutAskingAgain() async throws {
        let name = "ApplicationPreferencesTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(17, forKey: "chatTextSize")
        let peer = ApplicationPeer()
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), transport: peer)
        var authorizations = 0
        let delivery = Notices.Delivery(available: true, authorize: { authorizations += 1; return false },
                                        add: { _ in Issue.record("Unexpected notification") }, remove: { _ in })
        let workspace = Workspace(demo: true, host: host, welcomeDefaults: defaults, noticeDelivery: delivery)
        let model = workspace.application
        model.bind(workspace)
        await host.refresh()
        try await waitForSettings { model.current }
        let proposal = try #require(model.state?.pending.first)
        model.decide(proposal, allow: false)
        try await waitForSettings { model.current && model.pendingCount == 0 }
        #expect(model.menuBarAttention)
        await peer.change(["notifications.enabled": .boolean(true)])
        try await waitForSettings { authorizations > 0 && model.current }
        #expect(authorizations == 1)
        #expect(!workspace.notices.enabled && !defaults.bool(forKey: "alertsEnabled"))
        #expect(workspace.notices.issue != nil)
        #expect(model.state?.values["notifications.enabled"] == .boolean(false))
        #expect(await peer.edits == [["notifications.enabled"]])
    }
}

extension ApplicationPreferencesTests {
    @Test func offlineOptOutSurvivesRelaunchAndCorrectsHost() async throws {
        let name = "ApplicationPreferencesTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(17, forKey: "chatTextSize")
        defaults.set(true, forKey: "alertsEnabled")
        let peer = ApplicationPeer()
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let delivery = Notices.Delivery(available: true, authorize: {
            Issue.record("Unexpected notification reauthorization")
            return false
        }, add: { _ in }, remove: { _ in })
        do {
            let host = NativeHostStore(home: home, transport: peer)
            let first = Workspace(demo: true, host: host, welcomeDefaults: defaults, noticeDelivery: delivery)
            first.application.bind(first)
            await host.refresh()
            try await waitForSettings { first.application.current }
            #expect(first.application.state?.values["notifications.enabled"] == .boolean(true))
        }
        defaults.set(false, forKey: "alertsEnabled")
        let host = NativeHostStore(home: home, transport: peer)
        let next = Workspace(demo: true, host: host, welcomeDefaults: defaults, noticeDelivery: delivery)
        next.application.bind(next)
        await host.refresh()
        try await waitForSettings { next.application.current }
        #expect(!next.notices.enabled)
        #expect(next.application.state?.values["notifications.enabled"] == .boolean(false))
        #expect(await peer.edits == [["notifications.enabled"]])
    }

    @Test func libraryApprovalRequiresCurrentResolvedToolAndExactAudience() throws {
        let choice: ApplicationValues = ["id": .string("tool"), "revision": .string("current"),
                                         "roles": .list([.string("reviewer")]), "providers": .list([.string("codex")]),
                                         "enabled": .boolean(true)]
        let details: ApplicationValues = ["name": .string("Example"), "source": .string("shared"), "kind": .string("skill"),
                                          "effect": .string("Enable"), "remove": .boolean(false),
                                          "file_source": .string("/fixture/skill"), "script_count": .integer(2)]
        let operation = "library_apply"
        var arguments: ApplicationValues = ["choices": .list([.object(choice)])]
        func proposed() -> ApplicationState.Proposal {
            .init(id: "test", actor: "main", operation: operation, summary: nil, arguments: arguments)
        }
        #expect(proposed().needsToolReview)
        #expect(ReviewedTool.validated(proposed()) == nil)
        var tool = choice.merging(details) { _, new in new }
        arguments["reviewed_tools"] = .list([.object(tool)])
        let approved = try #require(ReviewedTool.validated(proposed())?.first)
        #expect(approved.name == "Example" && approved.scriptCount == 2 && approved.fileSource == "/fixture/skill")
        tool["revision"] = .string("replaced")
        arguments["reviewed_tools"] = .list([.object(tool)])
        #expect(ReviewedTool.validated(proposed()) == nil)
        tool["revision"] = .string("current")
        tool["roles"] = .list([.string("orchestrator")])
        arguments["reviewed_tools"] = .list([.object(tool)])
        #expect(ReviewedTool.validated(proposed()) == nil)
    }
}

extension ApplicationPreferencesTests {
    @Test func nativeReviewRequiresVerifiedScopeAndExplainsProviderControl() throws {
        let choice: ApplicationValues = ["id": .string("tool"), "revision": .string("reviewed"),
                                         "providers": .list([.string("codex")]), "roles": .list([.string("reviewer")]),
                                         "conversation_id": .string("leaf"), "enabled": .boolean(true)]
        let native: ApplicationValues = ["provider": .string("codex"), "enabled": .boolean(true), "partial": .boolean(false),
                                         "selectable": .boolean(false), "restricted": .boolean(false)]
        var tool = choice
        tool["source"] = .string("codex")
        tool["native"] = .object(native)
        tool["kind"] = .string("plugin")
        tool["effect"] = .string("Recommend this plugin.")
        tool["remove"] = .boolean(false)
        tool["project_id"] = .string("shop")
        tool["name"] = .string("Example")
        var arguments: ApplicationValues = ["choices": .list([.object(choice)]), "reviewed_tools": .list([.object(tool)])]
        func proposed() -> ApplicationState.Proposal {
            .init(id: "test", actor: "main", operation: "native_apply", summary: nil, arguments: arguments)
        }
        #expect(ReviewedTool.validated(proposed()) == nil)
        arguments["project_id"] = .string("shop")
        let item = try #require(ReviewedTool.validated(proposed())?.first)
        #expect(item.native?.selectable == false && item.native?.provider == "codex")
        #expect(item.projectID == "shop" && item.conversationID == "leaf")
    }

    @Test func serverActivationReviewsPinnedExecutableAndHidesPaths() async throws {
        let digest = String(repeating: "a", count: 64)
        let command = "/fixture/private/example"
        let details: [String: Any] = ["revision": "reviewed." + digest, "command": command, "executable_sha256": digest,
                                      "args": ["--data=/fixture/private/data"]]
        var row: ApplicationValues = [
            "id": .string("example"), "name": .string("example"), "source": .string("Multplx"), "kind": .string("mcp"),
            "revision": .string("reviewed"), "effect": .string("Enable server."), "providers": .list([.string("codex")]),
            "roles": .list([]), "enabled": .boolean(true), "remove": .boolean(false), "local_stdio": .boolean(true)
        ]
        func proposal() -> ApplicationState.Proposal {
            .init(id: "test", actor: "main", operation: "set_mcp_enabled", summary: nil,
                  arguments: ["name": .string("example"), "revision": .string("reviewed"), "enabled": .boolean(true),
                              "reviewed_tools": .list([.object(row)])])
        }
        #expect(ReviewedTool.validated(proposal()) == nil)
        row["file_detail"] = .string(String(decoding: try JSONSerialization.data(withJSONObject: details), as: UTF8.self))
        let item = try #require(ReviewedTool.validated(proposal())?.first)
        #expect(item.serverReview?.digest == digest)
        let view = HostedView(ApplicationToolReview(item: item, snapshot: AgentFixture.snapshot())
            .environment(\.accessibilityEnabled, true), width: 450, height: 600)
        defer { view.close() }
        func visible(_ text: String) -> Bool {
            view.widgetElements().contains { $0.label.contains(text) || $0.value.contains(text) }
        }
        try await view.wait(for: "server review") { visible("Copy executable path") }
        #expect(visible("Enable server.") && visible("Codex") && !visible("/fixture/private"))
    }
}

extension NativeSessionTests {
    @Test(arguments: ["set", "locate_project", "set_skill", "review_session", "review_history",
                      "safeServer", "privateServer"]) @MainActor
    func applicationReviewRequiresExplicitDecision(operation: String) async throws {
        let name = "ApplicationReviewTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(17, forKey: "chatTextSize")
        let peer = ApplicationPeer()
        switch operation {
        case "safeServer", "privateServer":
            let args = operation == "safeServer"
                ? ["--config=/fixture/Project #2/config.json", "--pass-through", "/fixture/input"]
                : ["--cookie", "/fixture/private-credential"]
            try await peer.prepare("add_mcp", arguments: ["server": .object([
                "name": .string("example"), "command": .string("/fixture/serve"), "transport": .string("stdio"),
                "targets": .list([.string("codex")]), "args": .list(args.map(ApplicationValue.string))
            ])])
        case "locate_project":
            try await peer.prepare(operation, arguments: ["project_id": .string("demo"), "path": .string("/fixture/private")])
        case "set_skill":
            try await peer.prepare(operation, arguments: ["skill_id": .string("opaque"), "enabled": .boolean(true)])
        case "review_session":
            try await peer.prepare(operation, arguments: ["conversation_id": .string("gone")])
        case "review_history":
            try await peer.prepare(operation, arguments: [:])
        default: break
        }
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), transport: peer)
        let workspace = Workspace(demo: true, host: host, welcomeDefaults: defaults)
        defer { withExtendedLifetime(workspace) {} }
        let model = workspace.application
        model.bind(workspace)
        await host.refresh()
        try await waitForSettings { model.current }
        let feed = host.events
        await feed.refresh()
        let event = try #require(feed.rows.first)
        feed.pin(event)
        let reviewed = try #require(model.proposal(for: event))
        #expect(workspace.activityCounts.approvals == 1)
        #expect(workspace.attentionCount == 1)
        #expect(model.pendingCount(for: AgentFixture.target("leaf")) == 1)
        #expect(model.pendingCount(for: AgentFixture.target("main")) == 1)
        #expect(model.pendingCount(for: AgentFixture.target("other")) == 0)
        let view = HostedView(VStack {
            ApplicationReview(model: model)
            ApplicationChanges(model: model)
            if let current = model.proposal(for: event) {
                ApplicationProposalReview(model: model, proposal: current, validation: nil, validate: { _ in
                    feed.detail == event && reviewed == current
                }, completion: { action, issue in
                    #expect(action == nil && issue == nil)
                })
            }
        }.environment(\.accessibilityEnabled, true))
        defer { view.close() }
        func visible(_ text: String) -> Bool {
            view.widgetElements().contains { $0.label.contains(text) || $0.value.contains(text) }
                || view.displayedText(text) != nil
        }
        func control(_ id: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == id }
        }
        try await view.wait(for: "decision buttons") { control("orbit-inbox-deny-change")?.isEnabled == true }
        #expect(control("settings-review-change") == nil && control("settings-allow-change") == nil)
        #expect(await peer.decisions.isEmpty)
        let allow = try #require(control("orbit-inbox-allow-change"))
        switch operation {
        case "set":
            #expect(visible("Show an attention dot in the menu bar."))
            #expect(visible("true → false"))
            try #require(allow.isEnabled)
            try allow.press()
        case "safeServer":
            #expect(allow.isEnabled && visible("--config=") && visible("Show path") && !visible("Private value"))
            #expect(!visible("fixture"))
        case "privateServer":
            #expect(!allow.isEnabled && visible("Decline this request") && !visible("private-credential"))
            let proposal = try #require(model.state?.pending.first)
            model.decide(proposal, allow: true)
            try #require(!model.busy)
        case "locate_project":
            #expect(allow.isEnabled && visible("Copy path") && !visible("/fixture/private"))
        case "set_skill":
            #expect(!allow.isEnabled && visible("Tool details are missing"))
        default:
            #expect(!allow.isEnabled && visible("This request is unavailable"))
        }
        if operation != "set" { try await view.pressWidget("Decline") }
        try await view.wait(for: "proposal removed") { model.current && model.pendingCount == 0 }
        #expect(await peer.decisions == [operation == "set"])
        #expect(workspace.activityCounts.approvals == 0)
        #expect(model.pendingCount(for: AgentFixture.target("leaf")) == 0)
        await feed.refresh()
        #expect(feed.rows.first?.status == (operation == "set" ? "applied" : "denied"))
        if operation == "set" {
            #expect(!model.menuBarAttention)
            try await view.pressWidget("Change history")
            try await view.wait(for: "applied change") { visible("true → false") && visible("applied") }
            try await view.pressWidget("Undo")
            try await view.wait(for: "restored preference") { model.current && model.menuBarAttention }
            try await view.wait(for: "worker switch") { control("settings-worker-access")?.isEnabled == true }
            #expect(control("settings-worker-mcp-proposals")?.isEnabled == false)
            try #require(control("settings-worker-access")).press()
            try await view.wait(for: "worker access") {
                model.current && model.state?.values["application.worker_access"] == .boolean(true)
            }
            #expect(await peer.edits == [["application.worker_access"]])
            #expect(model.state?.values["application.cli_access"] == .boolean(false))
            #expect(model.state?.values["application.worker_mcp_proposals"] == .boolean(false))
            try await view.wait(for: "worker proposal switch") { control("settings-worker-mcp-proposals")?.isEnabled == true }
            try #require(control("settings-worker-mcp-proposals")).press()
            try await view.wait(for: "worker proposal consent") {
                model.current && model.state?.values["application.worker_mcp_proposals"] == .boolean(true)
            }
            #expect(await peer.edits == [["application.worker_access"], ["application.worker_mcp_proposals"]])
        } else {
            #expect(model.menuBarAttention && model.state?.history.first?.status == "denied")
            #expect(await peer.edits.isEmpty)
        }
    }
}

@MainActor
struct InboxApplicationReviewTests {
    @Test(arguments: [false, true])
    func mountedReviewRecoversStaleApplicationRead(persistent: Bool) async throws {
        let domain = "InboxReview." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(17, forKey: "chatTextSize")
        let peer = ApplicationPeer()
        await peer.rejectReads(persistent ? 10 : 2)
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        let model = workspace.application
        await host.refresh()
        try await waitForSettings { host.isReady && !model.busy && model.issue != nil }
        try #require(await peer.actions == ["register", "read", "read"])
        let initialCursor = try #require(host.snapshot?.cursor)
        let notice = WorkspaceNotice.application(home: "home-main", id: "proposal")
        try #require(workspace.inbox.route(notice.inboxRoute, in: workspace))
        let view = HostedView(OrbitInbox(workspace: workspace).environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.wait(for: "pinned application review") {
            view.displayedText("Review a proposed change") != nil && host.events.detail?.correlationID == "proposal"
        }
        if persistent {
            try await view.wait(for: "manual recovery remains available") {
                host.events.isCurrent && (host.snapshot?.cursor ?? 0) > initialCursor && !model.busy
                    && view.displayedText("The workspace changed. Refresh and review the latest settings.") != nil
            }
            #expect(view.inboxButton("orbit-inbox-deny-change") == nil)
            #expect(view.inboxButton("orbit-inbox-allow-change") == nil)
            #expect(await peer.actions == ["register", "read", "read", "read"])
            #expect(await peer.decisions.isEmpty)
            #expect(workspace.activityCounts.approvals == 1)
            return
        }
        try await view.wait(for: "reconciled host and settings after stale reads") {
            model.current && host.events.isCurrent
        }
        try await view.wait(for: "current proposal after the stale reads") {
            model.current && host.events.isCurrent && view.inboxButton("orbit-inbox-deny-change") != nil
        }
        #expect(await peer.actions == ["register", "read", "read", "read"])
        #expect(await peer.decisions.isEmpty)
        let event = try #require(host.events.detail)
        #expect(model.proposal(for: event)?.id == "proposal")
        #expect(event.target == host.snapshot?.main?.target)
        try await view.pressInboxButton("orbit-inbox-deny-change", context: " after stale read recovery")
        try await view.wait(for: "exact decline confirmed") {
            view.window.attachedSheet == nil && host.events.rows.first?.status == "denied"
        }
        #expect(await peer.decisions == [false])
    }

    @Test func continuousWorkerUpdatesCannotHoldDecisionConfirmationOrResend() async throws {
        let domain = "InboxReview." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(17, forKey: "chatTextSize")
        let peer = ApplicationPeer()
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        defer { withExtendedLifetime(workspace) {} }
        let model = workspace.application
        await host.refresh()
        try await waitForSettings { model.current }
        let proposal = try #require(model.state?.pending.first)
        await peer.streamEvents(true)
        var replies = [String?]()
        model.decide(proposal, allow: true) { replies.append($0) }
        // Every projection announces a newer cursor before it returns.
        // Stop the stream even if a regression blocks confirmation forever.
        for _ in 0..<100 {
            if !replies.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!model.busy && host.hasLiveSnapshot && !host.isReady)
        #expect(model.unconfirmed == proposal.id)
        #expect(replies.count == 1 && replies[0]?.contains("unconfirmed") == true)
        #expect(await peer.overtakenSnapshots >= 2)
        model.decide(proposal, allow: true)
        await peer.streamEvents(false)
        await host.refresh()
        try await waitForSettings { model.current && model.unconfirmed == nil && model.pendingCount == 0 }
        #expect(model.state?.history.first?.status == "applied")
        #expect(replies.count == 1)
        #expect(await peer.decisions == [true])
    }

    @Test(arguments: ["missing", "failed", "denied", "revoked", "submitted", "handoff", "replaced", "differentOperation"])
    func savedReceiptAloneDoesNotConfirmApplicationChange(status: String) async throws {
        let domain = "InboxReview." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(17, forKey: "chatTextSize")
        let peer = ApplicationPeer()
        await peer.reportOutcome(status)
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        defer { withExtendedLifetime(workspace) {} }
        let model = workspace.application
        await host.refresh()
        try await waitForSettings { model.current }
        let proposal = try #require(model.state?.pending.first)
        var replies = [String?]()
        model.decide(proposal, allow: true) { replies.append($0) }
        try await waitForSettings { model.current && !replies.isEmpty }
        try #require(replies.count == 1)
        #expect(replies[0] != nil)
        #expect(await peer.decisions == [true])
        let audit = ["replaced", "differentOperation"].contains(status) ? "applied" : status
        #expect(model.state?.history.first?.status == (audit == "missing" ? nil : audit))
    }

    @Test(arguments: [true, false])
    func existingProposalExpandsInlineAndResolvesOnlyAfterExplicitAction(allow: Bool) async throws {
        let domain = "InboxReview." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(17, forKey: "chatTextSize")
        let peer = ApplicationPeer()
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        await host.refresh()
        try await waitForSettings { workspace.application.current }
        await peer.advanceTurn("running")
        await host.refresh()
        let notice = WorkspaceNotice.application(home: "home-main", id: "proposal")
        #expect(!notice.key.contains("proposal") && !notice.body.contains("Agent main"))
        #expect(workspace.inbox.route(notice.inboxRoute, in: workspace))
        let view = HostedView(OrbitInbox(workspace: workspace).environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.wait(for: "first inline review") {
            view.displayedText("Review a proposed change") != nil && host.events.isCurrent
        }
        let scroll = try #require(view.views(NSScrollView.self).first { $0.bounds.width > 500 })
        #expect(view.window.attachedSheet == nil && view.window.defaultButtonCell == nil)
        try await view.pressInboxButton("orbit-inbox-row-permission-app-proposal")
        try await view.wait(for: "collapsed review without deciding") {
            view.window.attachedSheet == nil && host.events.detail == nil
        }
        #expect(await peer.decisions.isEmpty)
        #expect(workspace.activityCounts.approvals == 1)
        #expect(workspace.inbox.route(notice.inboxRoute, in: workspace))
        try await view.wait(for: "reopened the same proposal") {
            view.displayedText("Review a proposed change") != nil && host.events.detail?.applicationAction?.id == "proposal"
        }
        try #require(workspace.application.current)
        let reopened = try #require(host.events.detail)
        try #require(workspace.application.proposal(for: reopened) != nil)
        try #require(reopened.target?.turnID == "running")
        #expect(view.window.attachedSheet == nil)
        await peer.advanceTurn(nil, validation: allow ? nil : "The task now has pending work.")
        await host.refresh()
        try await view.wait(for: "updated target in original review") {
            host.events.detail?.target == AgentFixture.target("main") && workspace.application.current
        }
        #expect(view.window.attachedSheet == nil && host.events.displayedDetail?.id == reopened.id)
        if !allow {
            try await view.wait(for: "updated validation while reviewing") {
                view.displayedText("The task now has pending work.") != nil
            }
            #expect(view.inboxButton("orbit-inbox-allow-change") == nil)
        }
        if allow {
            await peer.failNextDecision()
            try await view.pressInboxButton("orbit-inbox-allow-change", context: " after a turn change")
            try await view.wait(for: "rejected approval stays open") {
                view.displayedText("Finish the active work first.") != nil
            }
            #expect(await peer.decisions.isEmpty)
            #expect(workspace.activityCounts.approvals == 1)
        }
        await peer.interruptConfirmation()
        try await view.pressInboxButton(allow ? "orbit-inbox-allow-change" : "orbit-inbox-deny-change",
                                        context: allow ? " after a rejected decision" : " with a validation error")
        for _ in 0..<100 {
            if await peer.awaitingProjection { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let stalled = await peer.awaitingProjection
        #expect(stalled && !host.isReady && host.hasLiveSnapshot)
        #expect(workspace.application.busy && view.window.attachedSheet == nil && host.events.displayedDetail?.id == reopened.id)
        #expect(await peer.decisions == [allow])
        await peer.releaseProjection()
        try await view.wait(for: "confirmed decision replaces the inline controls") {
            view.window.attachedSheet == nil && workspace.activityCounts.approvals == 0 && host.events.isCurrent
        }
        #expect(await peer.decisions == [allow])
        #expect(view.views(NSScrollView.self).contains { $0 === scroll })
        #expect(host.events.rows.map(\.status) == [allow ? "applied" : "denied"])
        try await view.wait(for: "confirmed outcome for this proposal") {
            view.displayedText(allow ? "Allowed" : "Declined") != nil
                && view.inboxButton("orbit-inbox-allow-change") == nil
                && view.inboxButton("orbit-inbox-deny-change") == nil
        }
        #expect(workspace.inbox.pendingCount(for: AgentFixture.target("main"), in: workspace) == 0)
        #expect(workspace.inbox.route(notice.inboxRoute, in: workspace))
        #expect(workspace.inbox.destination(in: workspace) == nil)
    }
}
