import Foundation
import Testing
@testable import Multplx

struct WidgetRecordTests {
    @Test func oldAndRoutedQueueEntriesNeverOfferDraftControls() throws {
        let old = try JSONDecoder().decode(NativeQueueItem.self,
            from: Data(#"{"id":"old@1","text":"saved","held":false}"#.utf8))
        #expect(old.routed == nil)
        #expect(!old.userEditable)
        var item = old
        item.routed = true
        #expect(!item.userEditable)
        item.routed = false
        #expect(item.userEditable)
    }

    @Test func lastPendingRequiresExactPinsAndCurrentScope() throws {
        let snapshot = AgentFixture.snapshot()
        let pin = AgentFixture.target("other")
        func page(_ edges: [NativeDependency], projectID: String? = nil) -> NativeDependencyPage {
            NativeDependencyPage(ownerID: "owner", homeID: "home-main", cursor: 1, projectID: projectID,
                rows: [NativeDependencyRow(target: AgentFixture.target("leaf"), projectID: "shop",
                                           prerequisites: edges, gate: "dependencies", paused: false,
                                           queueReady: true)], nextBefore: nil)
        }
        let pending = NativeDependency(pin: pin, status: "pending", currentState: "idle")
        let done = NativeDependency(pin: AgentFixture.target("scope"), status: "satisfied", currentState: "completed")
        let stale = NativeDependency(pin: AgentFixture.target("other", revision: 1), status: "stale", currentState: "idle")
        let unknown = NativeDependency(pin: nil, status: "unknown", currentState: nil)
        try page([pending, done]).validateDependencies(in: snapshot)
        #expect(page([pending, done]).rows.first?.remaining == 1)
        #expect(page([done]).rows.first?.remaining == 0)
        #expect(page([pending, unknown]).rows.first?.remaining == nil)
        #expect(page([stale]).rows.first?.remaining == nil)
        #expect(throws: NativeHostError.invalidFrame) { try page([pending, pending]).validateDependencies(in: snapshot) }
        #expect(throws: NativeHostError.invalidFrame) {
            try page([pending], projectID: "shop").validateDependencies(in: snapshot)
        }
        var newer = AgentFixture.snapshot()
        newer.agents[3] = snapshot.agents[2]
        #expect(throws: NativeHostError.invalidFrame) { try page([pending]).validateDependencies(in: newer) }
        #expect(throws: NativeHostError.stale) {
            try page([pending]).validate(snapshot: snapshot, projectID: "shop", before: nil)
        }
    }
}

extension WidgetRecordTests {
    @Test func mainAnswerDoesNotAcquireTheSelectedProject() throws {
        var snapshot = AgentFixture.snapshot()
        snapshot.projects.append(NativeProject(id: "other", name: "Shop", path: "/fixture/Other/Shop"))
        let main = AgentFixture.target("main")
        func page(_ scope: String?, _ project: String?) -> NativeDecisionPage {
            let question = NativeEvent(id: "q", origin: main, category: "question", kind: "question",
                                       status: "saved", text: "Workspace?", actor: "agent",
                                       correlationID: "q", questionID: "q")
            let answer = NativeEvent(id: "a", origin: main, category: "activity", kind: "decision",
                                     status: "recorded", text: "Workspace", actor: "human",
                                     correlationID: "c", questionID: "q")
            let row = NativeDecision(question: question, decision: answer, reply: nil, submitted: false,
                                     choices: [], projectID: project, taskName: "Main")
            return NativeDecisionPage(ownerID: "owner", homeID: "home-main", cursor: 1, projectID: scope,
                                      rows: [row], nextBefore: nil)
        }
        for selected in ["shop", "other"] {
            snapshot.agents[0].projectID = selected
            try page(nil, nil).validateDecisions(in: snapshot)
            #expect(throws: NativeHostError.invalidFrame) {
                try page(selected, nil).validateDecisions(in: snapshot)
            }
            #expect(throws: NativeHostError.invalidFrame) {
                try page(selected, selected).validateDecisions(in: snapshot)
            }
        }
    }
}
