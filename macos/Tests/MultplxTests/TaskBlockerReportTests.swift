import Foundation
import Testing
@testable import Multplx

@MainActor @Test func latestBlockerIsAnExplicitCurrentReportNotAnExecutionState() throws {
    let agent = AgentFixture.snapshot().agents[3]
    let target = agent.target
    let origin = AgentFixture.target("other", turn: "settled")
    let text = String(repeating: "Update. ", count: 30) + "Waiting for access."
    let report = NativeEvent(id: "event", origin: origin, target: target, category: "update", kind: "blocked",
                             status: "reported", text: text, actor: "agent", actorID: agent.id, acknowledged: true)
    let progress = NativeEvent(id: "progress", origin: origin, target: target, category: "update", kind: "progress",
                               status: "reported", text: "Blocked earlier", actor: "agent", actorID: agent.id)
    #expect(agent.state == "idle")
    #expect(TaskBlockerReport.latest([report, progress], for: agent)?.text == text)
    var refreshed = agent
    refreshed.reportedBlocker = false
    #expect(TaskBlockerReport.latest([report], for: refreshed) == nil)
    refreshed.reportedBlocker = true
    #expect(TaskBlockerReport.latest([report], for: refreshed)?.text == text)
    #expect(TaskBlockerReport.latest([progress, report], for: agent) == nil)
    #expect(TaskBlockerReport.latest([progress], for: agent) == nil)
    #expect(TaskBlockerReport.latest([report], for: AgentFixture.snapshot().agents[2]) == nil)
}

@MainActor @Test func historicalOrUnverifiedBlockersStayOutOfTaskDetails() {
    let agent = AgentFixture.snapshot().agents[3]
    let target = agent.target
    func report(_ origin: NativeTarget, actor: String = "agent") -> NativeEvent {
        NativeEvent(id: "b", origin: origin, target: target, category: "update", kind: "blocked",
                    status: "reported", text: "Needs access", actor: actor, actorID: agent.id)
    }
    for old in [
        AgentFixture.target("other", generation: 2), AgentFixture.target("other", revision: 1),
        AgentFixture.target("other", owner: "old"), AgentFixture.target("other", execution: "old")
    ] {
        #expect(TaskBlockerReport.latest([report(old)], for: agent) == nil)
    }
    #expect(TaskBlockerReport.latest([report(target, actor: "host")], for: agent) == nil)
    var superseded = report(target)
    superseded.target = nil
    #expect(TaskBlockerReport.latest([superseded], for: agent) == nil)
    let resumed = NativeAgent(target: target, name: "Other", role: "researcher", provider: "cursor", state: "busy")
    #expect(TaskBlockerReport.latest([report(target)], for: resumed) == nil)
    let done = NativeEvent(id: "done", origin: target, target: target, category: "result", kind: "result",
                           status: "verified", text: "Complete", actor: "agent")
    #expect(TaskBlockerReport.latest([done, report(target)], for: agent) == nil)
}
