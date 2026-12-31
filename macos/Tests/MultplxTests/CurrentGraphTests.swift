import SwiftUI
import Testing
@testable import Multplx

private enum CurrentGraph {
    static func worker(_ id: String, _ state: String = "completed", accepted: Bool? = true,
                       revision: UInt64 = 2, parent: String = "main") -> NativeAgent {
        NativeAgent(target: AgentFixture.target(id, revision: revision), name: id,
                    role: id == "scope" ? "sub-orchestrator" : "researcher", provider: "codex",
                    state: state, parentID: parent, parentDelivered: accepted, hasPendingEffects: false)
    }

    static func snapshot(_ agents: [NativeAgent], questions: [NativeQuestion] = []) throws -> PortfolioSnapshot {
        var native = AgentFixture.snapshot()
        native.agents = Array(native.agents.prefix(1)) + agents
        native.questions = questions
        return try PortfolioSnapshot(native: native, home: AgentFixture.home)
    }

    static func visible(_ snapshot: PortfolioSnapshot, filters: OrbitFilters = .init()) -> Set<String> {
        let model = GraphModel(snapshot)
        return Set(filters.scene(model).bodies.compactMap { model.byID[$0.id]?.hostAgent?.id })
    }
}

@Test @MainActor func currentGraphCountsCurrentDelegatesAndRetainsAllConversations() throws {
    #expect(PortfolioCounts(.preview).label == "6 agents")
    var agents = (1...41).map { CurrentGraph.worker("accepted-\($0)") }
    agents += ["idle", "waiting", "busy"].map { CurrentGraph.worker($0, $0, accepted: false) }
    let snapshot = try CurrentGraph.snapshot(agents)
    #expect(PortfolioCounts(snapshot).label == "3 agents")
    #expect(CurrentGraph.visible(snapshot) == ["main", "idle", "waiting", "busy"])
    #expect(CurrentGraph.visible(snapshot, filters: OrbitFilters(includeHistory: true)).count == 45)
    #expect(snapshot.tasks.count == 44)
    #expect(snapshot.tasks.filter(\.isHistory).count == 41)
    let model = GraphModel(snapshot)
    #expect(OrbitFilters.matches(model, query: "accepted-41").map(\.title) == ["accepted-41"])
    let settled = try CurrentGraph.snapshot(Array(agents.prefix(41)))
    #expect(PortfolioCounts(settled).label == "0 agents")
    #expect(CurrentGraph.visible(settled) == ["main"])
}

@Test func currentGraphRequiresCurrentParentAcceptanceAndResurfacesFollowUps() throws {
    let key = PortfolioTask.key(for: AgentFixture.target("leaf"))
    // AgentFixture includes verified evidence at revisions 1 and 2. Neither
    // report is proof the parent delivered a revised assignment.
    for (state, accepted, revision, hidden) in [
        ("completed", nil, 2, false), ("completed", false, 2, false), ("completed", true, 2, true),
        ("idle", false, 3, false), ("busy", false, 3, false), ("completed", false, 3, false),
        ("completed", true, 3, true)
    ] as [(String, Bool?, UInt64, Bool)] {
        let worker = CurrentGraph.worker("leaf", state, accepted: accepted, revision: revision)
        let snapshot = try CurrentGraph.snapshot([worker])
        let node = try #require(GraphModel(snapshot).byID[key])
        #expect(node.isHistorical == hidden)
        #expect(CurrentGraph.visible(snapshot).contains("leaf") != hidden)
        #expect(snapshot.tasks.first?.artifacts.count == 2)
        if state == "completed", let accepted {
            #expect(node.statusLabel == (accepted ? "Accepted by parent" : "Awaiting parent acceptance"))
        }
    }
}

@Test func currentGraphPreservesPendingWorkAndIgnoresSupersededDecisions() throws {
    let worker = CurrentGraph.worker("leaf")
    for status in ["pending", "saved", "sent", "uncertain", "answered", "superseded"] {
        for kind in ["question", "permission"] {
            let question = NativeQuestion(id: "q", target: worker.target, kind: kind, text: "Check?", status: status)
            let snapshot = try CurrentGraph.snapshot([worker], questions: [question])
            #expect(CurrentGraph.visible(snapshot).contains("leaf") == !["answered", "superseded"].contains(status))
        }
    }
    let old = NativeQuestion(id: "old", target: AgentFixture.target("leaf", revision: 1),
                             kind: "permission", text: "Earlier?", status: "pending")
    #expect(CurrentGraph.visible(try CurrentGraph.snapshot([worker], questions: [old])) == ["main"])
    var queued = CurrentGraph.worker("queued")
    queued.queue = [.init(id: "later", text: "Review", held: true)]
    queued.paused = true
    var pending = CurrentGraph.worker("pending")
    pending.hasPendingEffects = true
    var legacy = CurrentGraph.worker("legacy")
    legacy.hasPendingEffects = nil
    var archived = CurrentGraph.worker("archived", "failed", accepted: false)
    archived.archived = true
    let work = [queued, pending, legacy, archived, CurrentGraph.worker("failed", "failed", accepted: false),
                CurrentGraph.worker("blocked", "blocked", accepted: false), CurrentGraph.worker("cancelled", "cancelled"),
                CurrentGraph.worker("retired", "retired")]
    #expect(CurrentGraph.visible(try CurrentGraph.snapshot(work)) == ["main", "queued", "pending", "legacy", "failed", "blocked"])
}

@Test @MainActor func currentGraphRetainsAncestryAndRevealsOnlyTheRequestedHistory() throws {
    let scope = CurrentGraph.worker("scope")
    let child = CurrentGraph.worker("child", parent: "scope")
    let previous = CurrentGraph.worker("previous", parent: "scope")
    let other = CurrentGraph.worker("other")
    let leaf = CurrentGraph.worker("leaf", accepted: false, parent: "child")
    let mixed = try CurrentGraph.snapshot([scope, child, previous, other, leaf])
    #expect(CurrentGraph.visible(mixed) == ["main", "scope", "child", "leaf"])
    #expect(PortfolioCounts(mixed).label == "3 agents")
    let settled = try CurrentGraph.snapshot([scope, child, previous, other, CurrentGraph.worker("leaf", parent: "child")])
    #expect(CurrentGraph.visible(settled) == ["main"])
    let model = GraphModel(settled)
    let key = PortfolioTask.key(for: leaf.target)
    let branch = PortfolioTask.key(for: scope.target)
    var filters = OrbitFilters(collapsed: [branch, "unrelated"])
    filters.reveal(key, in: model)
    #expect(CurrentGraph.visible(settled, filters: filters) == ["main", "scope", "child", "leaf"])
    #expect(!filters.includeHistory && filters.collapsed == ["unrelated"])
    filters.reconcile(GraphModel(mixed))
    #expect(filters.revealed == nil)
    #expect(CurrentGraph.visible(settled, filters: filters) == ["main"])
    filters.focusBranch(try #require(model.byID[branch]), in: model)
    #expect(CurrentGraph.visible(settled, filters: filters) == ["scope", "child", "previous", "leaf"])
    filters.clearFocus()
    #expect(CurrentGraph.visible(settled, filters: filters) == ["main"])
}

extension NativeSessionTests {
    @Test @MainActor func currentGraphFinderOpensPreviousConversationWithoutChangingTheGraph() async throws {
        try await openPreviousConversation(inWindow: false)
    }

    @Test @MainActor func previousConversationStaysAccessibleWithWindowFocusFeedback() async throws {
        try await openPreviousConversation(inWindow: true)
    }

    @MainActor private func openPreviousConversation(inWindow: Bool) async throws {
        let model = GraphModel(try CurrentGraph.snapshot([CurrentGraph.worker("previous")]))
        var presented = true
        var opened: NativeTarget?
        let finder = OrbitFinder(model: model,
                                 presented: Binding(get: { presented }, set: { presented = $0 })) {
            opened = $0.hostAgent?.target
        }
        let content = Group {
            if inWindow { finder.astraWindowControls() } else { finder }
        }
        let view = HostedView(content.environment(\.accessibilityEnabled, true), width: 410, height: 420)
        defer { view.close() }
        let target = AgentFixture.target("previous")
        let id = "orbit-open-\(PortfolioTask.key(for: target))"
        func button(_ id: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == id && $0.role == .button }
        }
        try await view.wait(for: "previous agents disclosure") { button("orbit-previous-agents") != nil }
        #expect(button(id) == nil)
        try #require(button("orbit-previous-agents")).press()
        try await view.wait(for: "previous conversation") { button(id) != nil }
        try #require(button(id)).press()
        try await view.wait(for: "open") { opened == target }
        #expect(!presented)
    }
}
