import SwiftUI
import Testing
@testable import Multplx

@MainActor
extension NativeSessionTests {
    /// Assert the first hierarchy synchronously, before the main actor can
    /// publish a result from TaskBrowser's background query.
    @Test(arguments: [false, true])
    func knownEmptyTasksAreAccessibleOnFirstLayout(filtered: Bool) throws {
        let main = ChatFixture.agent(state: "idle", turn: nil)
        let snapshot = try PortfolioSnapshot(native: ChatFixture.projection([main]), home: AgentFixture.home)
        try #require(snapshot.tasks.isEmpty)
        let filter = TaskFilter(search: filtered ? "absent" : "")
        let board = TaskBrowser(snapshot: snapshot, store: PortfolioStore(preview: true),
                                selected: .constant(nil), filter: .constant(filter), showAgent: { _ in })
        let home = HostedView(board.environment(\.accessibilityEnabled, true), width: 791, height: 500)
        defer { home.close() }
        let expected = filtered ? "No matching tasks" : "No active tasks"
        for _ in 0..<2 {
            let nodes = home.widgetElements()
            #expect(!nodes.contains { $0.id == "workspace-loading" })
            #expect(nodes.contains { $0.label == expected || $0.value == expected })
            #expect(nodes.contains { $0.label == "Reset search" && $0.isEnabled } == filtered)
        }
    }
}

@MainActor
private final class AccessibleBoardState: ObservableObject {
    @Published var snapshot: PortfolioSnapshot
    @Published var filter = TaskFilter()
    let store = PortfolioStore(preview: true)

    init(snapshot: PortfolioSnapshot) { self.snapshot = snapshot }
}

private struct AccessibleBoard: View {
    @ObservedObject var state: AccessibleBoardState

    var body: some View {
        TaskBrowser(snapshot: state.snapshot, store: state.store, selected: .constant(nil),
                    filter: $state.filter, showAgent: { _ in })
    }
}

@MainActor
extension NativeSessionTests {
    @Test func taskAccessibilityFollowsRefreshAndFiltersWithoutRemounting() async throws {
        let main = ChatFixture.agent(state: "idle", turn: nil)
        var worker = ChatFixture.agent("worker", state: "idle", turn: nil)
        worker.parentID = main.id
        let row = "task-row-" + PortfolioTask.key(for: worker.target)
        func projection(_ agents: [NativeAgent], cursor: UInt64) throws -> PortfolioSnapshot {
            try PortfolioSnapshot(native: ChatFixture.projection(agents, cursor: cursor), home: AgentFixture.home)
        }
        let state = AccessibleBoardState(snapshot: try projection([main], cursor: 1))
        let home = HostedView(AccessibleBoard(state: state).environment(\.accessibilityEnabled, true),
                              width: 791, height: 500)
        defer { home.close() }

        func empty(_ filtered: Bool) -> Bool {
            let nodes = home.widgetElements()
            let expected = filtered ? "No matching tasks" : "No active tasks"
            return !nodes.contains { $0.id == "workspace-loading" || $0.id.hasPrefix("task-row-") }
                && nodes.contains { $0.label == expected || $0.value == expected }
                && nodes.contains { $0.label == "Reset search" && $0.isEnabled } == filtered
        }

        try #require(empty(false))
        state.snapshot = try projection([main], cursor: 2)
        await Task.yield()
        try #require(empty(false))
        state.filter.search = "worker"
        try await home.wait(for: "empty search") { empty(true) }
        state.snapshot = try projection([main, worker], cursor: 3)
        try await home.wait(for: "new matching task") { skillTestButton(row, in: home.host) != nil }
        state.filter.search = "absent"
        try await home.wait(for: "no matching tasks") { empty(true) }
        let reset = try #require(home.widgetElements().first { $0.label == "Reset search" })
        try reset.press()
        try await home.wait(for: "restored task") {
            state.filter == TaskFilter() && skillTestButton(row, in: home.host) != nil
        }
        state.snapshot = try projection([main], cursor: 4)
        try await home.wait(for: "cleared board") { empty(false) && skillTestButton(row, in: home.host) == nil }
    }
}
