import Foundation
import Testing
@testable import Multplx

struct DependenciesWidgetTests {
    private func snapshot() throws -> PortfolioSnapshot {
        var host = AgentFixture.snapshot()
        for id in ["a", "b", "c", "d", "e", "f", "g"] {
            host.agents.append(NativeAgent(target: AgentFixture.target(id), name: id, role: "worker",
                                           provider: "codex", state: "waiting", projectID: "shop"))
        }
        return try PortfolioSnapshot(native: host, home: AgentFixture.home)
    }

    private func edge(_ id: String, _ status: String = "pending", revision: UInt64 = 2) -> NativeDependency {
        NativeDependency(pin: AgentFixture.target(id, revision: revision), status: status, currentState: nil)
    }

    private func row(_ id: String, _ edges: NativeDependency..., gate: String = "dependencies") -> NativeDependencyRow {
        NativeDependencyRow(target: AgentFixture.target(id), projectID: "shop", prerequisites: edges,
                            gate: gate, paused: false, queueReady: true)
    }

    @Test func lastForCountsOnlyUniqueDirectDependentsAcrossAssignments() throws {
        // leaf and other have the same short task ID, but different homes, conversations and projects.
        let records = [
            row("a", edge("leaf"), edge("scope", "satisfied")),
            row("b", edge("leaf"), gate: "capacity"),
            row("c", edge("other"), gate: "decision"),
            row("d", edge("other"), edge("leaf")),
            row("e", edge("other"), edge("scope", "stale", revision: 1)),
            row("f", edge("other"), NativeDependency(pin: nil, status: "unknown", currentState: nil)),
            row("g", edge("scope", "satisfied"), gate: "none")
        ]
        let ranking = try DependenciesWidgetRanking(records: records, snapshot: snapshot())
        #expect(ranking.summary.label == "2 tasks with missing links")
        #expect(ranking.ranked.first?.relationship == "a and 2 others need Details")
        #expect(ranking.ranked.first?.lastRequirement == "Final prerequisite for 2 tasks")
        let single = try DependenciesWidgetRanking(records: [row("a", edge("scope"))], snapshot: snapshot())
        #expect(single.summary.label == "a needs Launch")
        #expect(ranking.ranked.map(\.lastFor) == [2, 1])
        #expect(ranking.ranked.map(\.dependents.count) == [3, 4])
        #expect(ranking.ranked.map(\.task.title) == ["Details", "Dates"])
        #expect(ranking.ranked.first?.dependents[1].otherLimits == "Capacity full")
        #expect(ranking.ranked.last?.dependents.first?.otherLimits == "Decision pending")
        #expect(ranking.unresolved.map(\.task.title) == ["e", "f"])
        #expect(ranking.met.map(\.task.title) == ["g"])
    }

    @Test func stalePinWrongProjectAndDuplicateRowsFailClosed() throws {
        let portfolio = try snapshot()
        let duplicate = row("a", edge("leaf"))
        for invalid in [[duplicate, duplicate], [row("a", edge("leaf", revision: 1))],
                        [row("other", edge("leaf"))], [row("a", edge("a"))]] {
            #expect(throws: NativeHostError.self) {
                try DependenciesWidgetRanking(records: invalid, snapshot: portfolio)
            }
        }
    }

    @MainActor @Test func requiresCompletePagesWithoutCycles() async throws {
        let portfolio = try snapshot()
        func page(_ id: String, next: String?) -> NativeDependencyPage {
            NativeDependencyPage(ownerID: "owner", homeID: "home-main", cursor: 1, projectID: nil,
                                 rows: [row(id, edge("leaf"))], nextBefore: next)
        }
        let result = try await DependenciesWidgetRanking.load(snapshot: portfolio) { token in
            token == nil ? page("a", next: "next") : page("b", next: nil)
        }
        #expect(result.ranked.first?.lastFor == 2)
        await #expect(throws: NativeHostError.self) {
            try await DependenciesWidgetRanking.load(snapshot: portfolio) { token in
                if token != nil { throw NativeHostError.stale }
                return page("a", next: "next")
            }
        }
        await #expect(throws: NativeHostError.self) {
            try await DependenciesWidgetRanking.load(snapshot: portfolio) { _ in page("a", next: "next") }
        }
    }
}
