import Foundation
import Testing
@testable import Multplx

struct ProjectsWidgetTests {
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
