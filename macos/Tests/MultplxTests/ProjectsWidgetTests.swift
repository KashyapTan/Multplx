import Foundation
import SwiftUI
import Testing
@testable import Multplx

struct ProjectsWidgetTests {
    @MainActor @Test func projectLinksDistinguishThreadsAndOpenTheRightTask() async throws {
        var state = AgentFixture.snapshot()
        let first = AgentFixture.sidebarThread(1234, title: "New conversation")
        let second = AgentFixture.sidebarThread(5678, title: "New conversation")
        state.agents = [state.agents[0], first, second]
        state.agents[0].projectID = "shop"
        state.questions = []
        let host = NativeHostStore(home: AgentFixture.home, transport: ChatPeer(state))
        await host.refresh()
        let workspace = Workspace(demo: false, host: host)
        let snapshot = try #require(workspace.store.snapshot)
        var detail: WidgetContext.Inspector?
        let context = WidgetContext(workspace: workspace, snapshot: snapshot, size: CGSize(width: 272, height: 204),
                                    collapsed: false, stale: false) { detail = $0 }
        let view = HostedView(ProjectsWidget(context: context).environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.pressWidget("Shop")
        let inspector = try #require(detail)
        let project = HostedView(inspector {}.environment(\.accessibilityEnabled, true), width: 410, height: 388)
        defer { project.close() }
        try await project.wait(for: "project links") {
            project.widgetElements().filter { $0.label.hasPrefix("Open New conversation") }.count == 2
        }
        let links = project.widgetElements().map(\.label)
        #expect(links.contains("Open New conversation · 1234"))
        try await project.pressWidget("Open New conversation · 5678")
        #expect(workspace.selected == PortfolioTask.key(for: second.target))
    }

    @Test func registeredCheckoutsRemainDistinctAndDefaultNeverMovesWork() throws {
        var host = AgentFixture.snapshot()
        host.projects.append(NativeProject(id: "two", name: "Shop", path: "/fixture/two"))
        host.agents[0].projectID = "two"
        host.agents[3].projectID = "gone"
        for (name, state) in [("one", "busy"), ("two", "completed"), ("three", "queued")] {
            host.agents.append(NativeAgent(target: AgentFixture.target(name), name: name, role: "researcher",
                                           provider: "codex", state: state, projectID: "shop"))
        }
        let portfolio = try PortfolioSnapshot(native: host, home: AgentFixture.home)
        let rows = ProjectsWidgetRow.rows(portfolio)
        #expect(rows.map(\.id) == ["two", "shop"])
        #expect(Set(rows.map(\.label)).count == 2)
        #expect(rows.first?.isDefault == true)
        #expect(rows.first?.work.isEmpty == true)
        let shop = try #require(rows.last)
        #expect(rows.first?.status == "No tasks yet")
        #expect(shop.status == "1 running, 2 waiting")
        #expect(shop.running == 1)
        #expect(shop.waiting == 2)
        #expect(shop.active.count == 3)
        #expect(shop.work.count == 4)
        let main = try #require(host.main?.target)
        #expect(shop.current(in: portfolio, home: main))
        #expect(!shop.current(in: portfolio, home: AgentFixture.target("main", owner: "other")))
        host.projects[0] = NativeProject(id: shop.id, name: shop.project.name, path: "/changed")
        let moved = try PortfolioSnapshot(native: host, home: AgentFixture.home)
        #expect(!shop.current(in: moved, home: main))
        #expect(!shop.current(in: nil, home: main))
    }
}
