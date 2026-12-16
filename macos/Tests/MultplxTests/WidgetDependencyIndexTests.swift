import Foundation
import Testing
@testable import Multplx

struct WidgetDependencyIndexTests {
    private func page(_ rows: [NativeDependencyRow], cursor: UInt64 = 1) -> NativeDependencyPage {
        NativeDependencyPage(ownerID: "owner", homeID: "home-main", cursor: cursor,
                             projectID: nil, rows: rows, nextBefore: nil)
    }

    private func row(_ target: NativeTarget, _ edges: [NativeDependency]) -> NativeDependencyRow {
        NativeDependencyRow(target: target, projectID: "shop", prerequisites: edges,
                            gate: "dependencies", paused: false, queueReady: true)
    }

    @Test func fullPagePreservesResultsRegardlessOfAgentOrder() throws {
        var state = AgentFixture.snapshot()
        for index in state.agents.count..<500 {
            state.agents.append(NativeAgent(target: AgentFixture.target("worker-\(index)"), name: "Worker \(index)",
                                           role: "worker", provider: "codex", state: "idle", projectID: "shop"))
        }
        let links = state.agents.suffix(16).map {
            NativeDependency(pin: $0.target, status: "pending", currentState: "idle")
        }
        let records = page(state.agents.dropLast(16).suffix(40).map { row($0.target, links) })
        try records.validate(snapshot: state, projectID: nil, before: nil)
        try records.validateDependencies(in: state)
        state.agents.reverse()
        try records.validateDependencies(in: state)
        #expect(records.rows.count == 40)
        #expect(records.rows.allSatisfy { $0.remaining == 16 })
        #expect(throws: NativeHostError.stale) {
            try page(records.rows, cursor: 2).validate(snapshot: state, projectID: nil, before: nil)
        }
    }

    @Test func scheduledPinResolvesToCurrentExecutionOfSameAssignment() throws {
        let state = AgentFixture.snapshot()
        let current = AgentFixture.target("other")
        let scheduled = NativeTarget(homeID: current.homeID, ownerID: current.ownerID, epoch: current.epoch,
                                     conversationID: current.conversationID, taskID: current.taskID,
                                     attemptID: current.attemptID, generation: current.generation,
                                     revision: current.revision, executionID: "prior", sessionID: nil, turnID: "prior")
        let edge = NativeDependency(pin: scheduled, status: "pending", currentState: "idle")
        let records = page([row(AgentFixture.target("leaf"), [edge])])
        try records.validateDependencies(in: state)
        let snapshot = try PortfolioSnapshot(native: state, home: AgentFixture.home)
        let ranking = try DependenciesWidgetRanking(records: records.rows, snapshot: snapshot)
        #expect(ranking.ranked.first?.lastFor == 1)
        #expect(ranking.ranked.first?.task.nativeTarget == current)
    }

    @Test func lookupPreservesExactRecipientAndAssignmentScopedEdges() throws {
        let state = AgentFixture.snapshot()
        let target = AgentFixture.target("leaf")
        let pin = AgentFixture.target("other")
        let pending = NativeDependency(pin: pin, status: "pending", currentState: "idle")
        let old = AgentFixture.target("other", revision: 1)
        let stale = NativeDependency(pin: old, status: "stale", currentState: "idle")
        try page([row(target, [stale])]).validateDependencies(in: state)
        try page([row(target, [pending])]).validateDependencies(in: state)
        let duplicate = row(target, [pending])
        for invalid in [
            [row(AgentFixture.target("leaf", turn: "replaced"), [pending])],
            [row(AgentFixture.target("leaf", execution: "changed"), [pending])],
            [row(target, [NativeDependency(pin: old, status: "pending", currentState: "idle")])],
            [row(target, [NativeDependency(pin: pin, status: "stale", currentState: "idle")])],
            [row(target, [NativeDependency(pin: AgentFixture.target("missing"), status: "pending", currentState: "idle")])],
            [row(target, [pending, pending])],
            [duplicate, duplicate]
        ] {
            #expect(throws: NativeHostError.invalidFrame) {
                try page(invalid).validateDependencies(in: state)
            }
        }
        var ambiguous = state
        ambiguous.agents.append(state.agents[3])
        #expect(throws: NativeHostError.invalidFrame) {
            try page([duplicate]).validateDependencies(in: ambiguous)
        }
    }
}
