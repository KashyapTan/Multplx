import SwiftUI
import Testing
@testable import Multplx

/// The widget board receives a real projection. Every request terminates here,
/// including background subscriptions started by mounting a widget.
private actor WidgetBoardPeer: NativeHostTransport {
    private struct Frame<Body: Encodable>: Encodable {
        let v = 1
        let id, type: String
        var snapshot: NativeHostSnapshot?
        var page: Body?
    }

    private var dependenciesUnavailable = true
    private(set) var reports: [String] = []

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let payload = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let op = try #require(payload["op"] as? String)
        let origin = AgentFixture.target("leaf")
        let counts = NativeEventCounts(questions: 1, approvals: 0, results: 0)
        let encoder = JSONEncoder()
        switch op {
        case "hello", "snapshot":
            var snapshot = AgentFixture.snapshot()
            snapshot.inboxCounts = counts
            snapshot.agents[1].queue = [NativeQueueItem(id: "message", text: "Private draft", held: true, routed: false)]
            snapshot.agents[2].questionAccountMatches = true
            return try encoder.encode(Frame<String>(id: id, type: "snapshot", snapshot: snapshot))
        case "read_dependencies":
            // A page from another revision must never populate the card.
            let cursor: UInt64 = dependenciesUnavailable ? 0 : 1
            dependenciesUnavailable = false
            let edge = NativeDependency(pin: AgentFixture.target("scope"), status: "pending", currentState: "idle")
            let row = NativeDependencyRow(target: origin, projectID: "shop", prerequisites: [edge],
                                          gate: "dependencies", paused: false, queueReady: true)
            let page = NativeDependencyPage(ownerID: "owner", homeID: "home-main", cursor: cursor,
                                            projectID: nil, rows: [row], nextBefore: nil)
            return try encoder.encode(Frame(id: id, type: "dependencies", page: page))
        case "read_decisions":
            let question = NativeEvent(id: "prompt", origin: origin, category: "question", kind: "question", status: "sent",
                                       text: "Keep receipts?", actor: "agent", correlationID: "q", questionID: "q")
            let decision = NativeEvent(id: "decision", origin: origin, category: "activity", kind: "decision", status: "saved",
                                       text: "Keep for 30 days.", actor: "human", correlationID: "a", questionID: "q")
            let row = NativeDecision(question: question, decision: decision, reply: nil, submitted: true,
                                     choices: [], projectID: "shop", taskName: "Receipt validation")
            let page = NativeDecisionPage(ownerID: "owner", homeID: "home-main", cursor: 1,
                                          projectID: nil, rows: [row], nextBefore: nil)
            return try encoder.encode(Frame(id: id, type: "decisions", page: page))
        case "read_events":
            let event = NativeEvent(id: "update", origin: origin, target: origin, category: "update", kind: "failed",
                                    status: "reported", text: "Mobile export omitted tax", timestampMs: 1762874431000, actor: "agent")
            let page = NativeEventPage(ownerID: "owner", homeID: "home-main", cursor: 1, counts: counts, events: [event])
            return try encoder.encode(Frame(id: id, type: "events", page: page))
        case "read_evidence":
            let report = try #require(payload["evidence_id"] as? String)
            reports.append(report)
            return try JSONSerialization.data(withJSONObject: [
                "v": 1, "id": id, "type": "artifact", "evidence_id": report, "text": "Receipt #42", "truncated": false
            ])
        case "read_performance":
            return try JSONSerialization.data(withJSONObject: [
                "v": 1, "id": id, "type": "performance", "owner_id": "owner", "observed_at_ms": 1762874451000,
                "monotonic_ns": 22000000, "cpu_ns": 56000, "footprint_bytes": 32800000
            ])
        default:
            Issue.record("Unexpected widget request \(op)")
            throw NativeHostError.invalidFrame
        }
    }
}

private struct HostedBoard: View {
    let workspace: Workspace
    let snapshot: PortfolioSnapshot
    @State private var expanded: WidgetKind?
    @State private var inspector: WidgetInspector?

    var body: some View {
        OrbitTaskTile(workspace: workspace, snapshot: snapshot, expanded: $expanded, inspector: $inspector)
            .overlay { WidgetInspectorOverlay(selection: $inspector) }
            .defaultAppStorage(workspace.widgetDefaults)
            .environment(workspace).environment(workspace.host).environment(workspace.store)
            .environmentObject(workspace.chat)
            .environment(\.scenePhase, .active)
    }
}

@Suite(.serialized) @MainActor struct WidgetRenderingTests {
    @Test(arguments: [CGFloat(300), CGFloat(600)])
    func settingsKeepVisibilityAndFoldingIndependent(width: CGFloat) async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: name),
                                   transport: WidgetBoardPeer())
        await host.refresh()
        let key = WidgetPreferences.key(try #require(host.snapshot).homeID)
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        let view = HostedView(VStack(alignment: .leading) { WidgetSettings(workspace: workspace) }
            .defaultAppStorage(defaults)
            .environment(\.accessibilityEnabled, true), width: width, height: 1300)
        defer { view.close() }

        func saved() -> WidgetItem { WidgetLayout(data: defaults.data(forKey: key) ?? Data())[.tasks] }
        func showing(_ label: String) -> Bool { view.widgetElements().contains { $0.label == label } }

        try await view.wait(for: "Widget information") { showing("About Tasks") }
        #expect(view.widgetElements().contains { $0.menuName == "Arrange Tasks" })
        if width >= 600 {
            // The enabled row's native menu must not stretch its height to the source SVG's 96 pt.
            let elements = view.widgetElements()
            let first = try #require(elements.first { $0.label == "About Tasks" }?.frame)
            let next = try #require(elements.first { $0.label == "About Dependencies" }?.frame)
            let pitch = abs(first.midY - next.midY)
            #expect(pitch >= 28 && pitch <= 50)
        }
        #expect(!showing("Hide Dependencies"))
        #expect(view.widgetElements().allSatisfy { $0.value != WidgetKind.tasks.detail })
        try await view.pressWidget("Arrange widgets")
        try await view.wait(for: "Arrangement help") {
            view.widgetElements().contains { $0.value.contains("Drag a title") }
        }
        try await view.pressWidget("Collapse Tasks")
        try await view.wait(for: "Folded task widget") { showing("Expand Tasks") && saved().collapsed }
        try await view.pressWidget("Hide Tasks")
        try await view.wait(for: "Hidden task widget") { showing("Show Tasks") && saved().hidden }
        #expect(saved().enabled && !showing("Expand Tasks"))
        try await view.pressWidget("Show Tasks")
        try await view.wait(for: "Restored task widget") { showing("Expand Tasks") && saved().visible }
        #expect(saved().collapsed)
        try await view.pressWidget("Expand Tasks")
        try await view.wait(for: "Expanded task widget") { saved() == WidgetItem(.tasks) }
    }

    @Test(arguments: WidgetKind.allCases)
    func compactEnlargedAndFolded(_ kind: WidgetKind) async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let root = FileManager.default.temporaryDirectory.appending(path: name)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let peer = WidgetBoardPeer()
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        await host.refresh()
        let native = try #require(host.snapshot)
        let key = WidgetPreferences.key(native.homeID)
        var layout = WidgetLayout()
        layout.enable(.tasks, false)
        layout.enable(kind, true)
        layout[kind].placement = TaskTilePlacement(width: 210, height: 140)
        let initial = try #require(layout.data)
        defaults.set(initial, forKey: key)

        try #require(!Notices.Delivery.system.available)
        try #require(!CalendarWidget.available(demo: false, info: Bundle.main.infoDictionary))
        let power = StayAwakePower(acquire: { _, _ in Issue.record("Unexpected power request"); return nil }, release: { _ in false })
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults, awake: StayAwakeSession(power: power))
        let snapshot = try #require(workspace.store.snapshot)
        switch kind {
        case .notes:
            let file = NotesWidgetFile(home: host.home, homeID: native.homeID)
            try file.save(Data("Review totals".utf8), replacing: nil)
        case .resumePoints:
            let point = ResumePoint(id: ResumePoint.key(native.agents[2], in: native), tab: "Task", message: nil, date: .now)
            workspace.resumePoints.record(point, defaults: defaults)
        case .screenshotTray:
            // Fill the viewport so AppKit measures actual rows even on systems
            // that stretch a short scroll document to its clip view.
            let store = CopyTrayStore(home: host.home, homeID: native.homeID)
            for index in 1...16 { try await store.save(.text("Saved receipt \(index)")) }
        default: break
        }

        let view = HostedView(HostedBoard(workspace: workspace, snapshot: snapshot)
            .environment(\.accessibilityEnabled, true), width: 832, height: 550)
        defer { view.close() }

        func checkViewport() {
            for scroll in view.views(NSScrollView.self) where !scroll.hasHorizontalScroller {
                if let document = scroll.documentView {
                    #expect(document.bounds.width <= scroll.contentSize.width + 1, "\(kind.title) content must fit the viewport")
                }
            }
        }
        func shows(_ text: String) -> Bool {
            view.widgetElements().contains { $0.label == text || $0.value == text }
        }
        func waitFor(_ text: String) async throws {
            try await view.wait(for: text) { shows(text) }
        }
        func inspect(_ row: String, close: String, detail: String? = nil) async throws {
            try await view.pressWidget(row)
            let inspector = "widget-inspector-" + kind.rawValue
            try await view.wait(for: inspector) { view.widgetElements().contains { $0.id == inspector } }
            if let detail { try await waitFor(detail) }
            if kind == .artifacts {
                try await waitFor("Copy artifact path")
                #expect(!shows("report.md"))
            }
            if kind == .projects {
                let checkout = try #require(native.projects.first)
                #expect(!shows(checkout.path))
            }
            try await view.pressWidget(close)
            try await view.wait(for: "Dismiss \(inspector)") { !view.widgetElements().contains { $0.id == inspector } }
        }

        try await waitFor("Enlarge " + kind.title)
        if kind == .dependencies {
            try await waitFor("Dependencies unavailable. Retry")
            #expect(!shows("Details needs Launch"))
            try await view.pressWidget("Dependencies unavailable. Retry")
        }
        try await view.wait(for: "\(kind.title) compact data") { content(kind, view.widgetElements()) }
        checkViewport()
        switch kind {
        case .tasks: #expect(!shows("History · 0"))
        case .stayAwake: #expect(!shows("Set timer to 30 minutes"))
        case .screenshotTray:
            try await waitFor("Preview saved text")
            #expect(view.views(NSSlider.self).isEmpty)
            #expect(!view.widgetElements().contains { $0.role == .slider })
        default: break
        }

        try await view.pressWidget("Enlarge " + kind.title)
        try await waitFor("Close enlarged " + kind.title)
        try await view.wait(for: "\(kind.title) enlarged data") { content(kind, view.widgetElements()) }
        #expect(!shows("Collapse " + kind.title))
        checkViewport()

        switch kind {
        case .tasks:
            try await waitFor("History · 0")
            try await view.pressWidget("Details · Shop · Details · Blocked")
            let task = try #require(snapshot.tasks.first { $0.nativeTarget == AgentFixture.target("leaf") })
            try await view.wait(for: "Selected task") { workspace.selected == task.key }
            workspace.sheet = nil
        case .dependencies: try await inspect("Details needs Launch", close: "Close Dependencies")
        case .questions: try await inspect("Include tax? From Details in Shop", close: "Close questions")
        case .draftsQueues:
            #expect(!view.widgetElements().contains { ($0.label + $0.value).contains("Private draft") })
            try await view.pressWidget("Launch")
            try await view.wait(for: "Held message's chat") { workspace.sheet?.agent != nil }
            #expect(workspace.sheet?.agent?.node.hostAgent?.target == AgentFixture.target("scope"))
            #expect(workspace.sheet?.agent?.workspaceTab == .transcript)
            #expect(workspace.chat.drafts.drafts(for: AgentFixture.target("scope")).expanded)
            workspace.sheet = nil
        case .resumePoints:
            try await view.pressWidget("Details")
            try await view.wait(for: "Saved task tab") { workspace.sheet?.agent?.workspaceTab == .task }
            #expect(workspace.sheet?.agent?.node.hostAgent?.target == AgentFixture.target("leaf"))
            workspace.sheet = nil
        case .decisionHistory:
            try await inspect("Keep receipts?", close: "Close decision history", detail: "No linked reply recorded.")
        case .projectUpdates:
            try await inspect("Shop, Failed", close: "Close project update", detail: "Mobile export omitted tax")
            try await view.pressWidget("Mark Shop visited on this Mac")
            try await view.wait(for: "Read event removed") { !shows("Shop, Failed") }
        case .artifacts:
            #expect(await peer.reports.isEmpty)
            #expect(!shows("Receipt #42"))
            try await inspect("Report", close: "Close Verified report", detail: "Receipt #42")
            #expect(await peer.reports == ["e1"])
        case .projects:
            try await inspect("Shop", close: "Close Project", detail: "Copy project path")
        case .stayAwake: try await waitFor("Set timer to 30 minutes")
        case .screenshotTray:
            try await resizePreviews(in: view)
        default: break
        }

        try await view.pressWidget("Close enlarged " + kind.title)
        try await view.pressWidget("Collapse " + kind.title)
        try await waitFor("Expand " + kind.title)
        #expect(!shows("Enlarge " + kind.title))
        #expect(WidgetLayout(data: defaults.data(forKey: key) ?? Data())[kind].collapsed)
        switch kind {
        case .tasks: try await waitFor("Tasks, 3 active, 0 past")
        case .questions: try await waitFor("Questions, 1 open")
        case .decisionHistory: try await waitFor("0 answers with a linked reply in the current snapshot")
        case .draftsQueues: try await waitFor("1 queued")
        case .resumePoints:
            try await view.wait(for: "Last visit") {
                view.widgetElements().contains { $0.value.hasSuffix("Last visited Details") }
            }
        case .projectUpdates: try await waitFor("0 new events")
        case .artifacts: try await waitFor("3 reports")
        case .projects: try await waitFor("1 project")
        case .usage:
            try await view.wait(for: "Provider summary") {
                view.widgetElements().contains { $0.value.hasPrefix("Codex, ") }
            }
        case .notes: try await waitFor("On this Mac")
        case .reviewGroups: try await waitFor("Review groups, 0 of 0 ready")
        case .screenshotTray: try await waitFor("16 saved")
        default: break
        }
        try await view.pressWidget("Expand " + kind.title)
        try await waitFor("Enlarge " + kind.title)
        #expect(WidgetLayout(data: defaults.data(forKey: key) ?? Data()) == layout)
        if kind == .screenshotTray {
            #expect(view.views(NSSlider.self).isEmpty)
            #expect(!view.widgetElements().contains { $0.role == .slider })
        }
        if kind != .projectUpdates {
            try await view.wait(for: "\(kind.title) restored data") { content(kind, view.widgetElements()) }
        }
        #expect(host.hasLiveSnapshot)
    }

    private func resizePreviews<Content>(in view: HostedView<Content>) async throws {
        try await view.wait(for: "Copy Tray size slider in \(view.host.bounds)") { !view.views(NSSlider.self).isEmpty }
        let slider = try #require(view.views(NSSlider.self).first)
        let grid = try #require(view.views(NSScrollView.self).first)
        let document = try #require(grid.documentView)
        try await view.wait(for: "Populated Copy Tray grid, viewport \(grid.contentSize)") {
            view.host.layoutSubtreeIfNeeded()
            return document.bounds.height > grid.contentSize.height
        }
        let height = document.bounds.height
        let frame = slider.convert(slider.bounds, to: nil)
        let gridFrame = grid.convert(grid.bounds, to: nil)
        try #require(!frame.isEmpty && frame.minY >= gridFrame.maxY, "Slider \(frame), grid \(gridFrame)")
        try #require(!slider.isHiddenOrHasHiddenAncestor && slider.isEnabled)
        // Navigation alone cannot detect an overlay blocking the actual control.
        let point = view.window.convertPoint(toScreen: NSPoint(x: frame.midX, y: frame.midY))
        let hit = try #require(view.host.accessibilityHitTest(point) as AnyObject?, "Slider \(frame)")
        #expect(hit.accessibilityRole?() == .slider, "Slider \(frame), grid \(gridFrame)")
        #expect(hit.accessibilityIdentifier?() == "copy-tray-tile-size")
        #expect(hit.accessibilityLabel?() == "Tile size")

        let initial = slider.doubleValue
        slider.moveRight(nil)
        try #require(slider.doubleValue == initial + 8)
        // AppKit may report false for a delivered increment. Check every
        // resulting value, then verify the grid crosses a column boundary.
        for _ in 0..<10 {
            let before = slider.doubleValue
            _ = slider.accessibilityPerformIncrement()
            try #require(slider.doubleValue == before + 8)
            await Task.yield()
        }
        try await view.wait(for: "Larger previews, original grid height \(height), viewport \(grid.contentSize)") {
            document.bounds.height > height
        }
    }

    private func content(_ kind: WidgetKind, _ elements: [HostedWidgetElement]) -> Bool {
        func row(_ name: String, _ value: String = "") -> Bool {
            elements.contains { $0.label == name && (value.isEmpty || $0.value.contains(value)) }
        }
        switch kind {
        case .tasks: return row("Details · Shop · Details · Blocked")
        case .dependencies: return row("Details needs Launch", "Final prerequisite for one task")
        case .questions: return row("Include tax? From Details in Shop")
        case .decisionHistory: return row("Keep receipts?", "Keep for 30 days.")
        case .draftsQueues: return row("Launch", "1 queued, Held for editing")
        case .resumePoints: return row("Details", "Task tab in Shop")
        case .projectUpdates: return row("Shop, Failed", "Mobile export omitted tax")
        case .gitPullRequests: return row("Show pull requests") && !row("Open Changes")
        case .artifacts: return row("Report", "Current assignment") && row("Original", "Earlier assignment")
        case .projects: return row("Shop", "Details is blocked")
        case .usage: return row("Codex") && row("Main")
        case .performance: return row("CPU") && row("Memory")
        case .notes: return row("Notes", "Review totals")
        case .reviewGroups: return row("Create a review group")
        case .stayAwake: return row("Increase minutes") && row("Open lid")
        case .calendar: return elements.contains { $0.value == "Events unavailable in this session." }
        case .screenshotTray: return row("Paste text or image into Copy Tray")
        }
    }
}
