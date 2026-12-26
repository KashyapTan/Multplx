import Foundation
import Testing
@testable import Multplx

@MainActor
struct AgentDisclosureTests {
    @Test func previewKeepsShortTextAndRespectsGraphemeAndLineBoundaries() {
        #expect(AgentDisclosure.preview("Done\n\nReady to review") == nil)
        #expect(AgentDisclosure.preview("One\r\nTwo\nThree\nFour") == "One\r\nTwo\nThree…")
        #expect(AgentDisclosure.preview("Intro.\n\nMore text.\nLast line") == "Intro.…")
        #expect(AgentDisclosure.preview("Intro.\n\n\nMore text.") == "Intro.…")
        let boundary = String(repeating: "a", count: 199) + "👩🏽‍💻"
        #expect(AgentDisclosure.preview(boundary) == nil)
        #expect(AgentDisclosure.preview(boundary + "z") == boundary + "…")
    }

    @Test func latestUpdatePreservesAllVerbatimTextBeyondThePreview() throws {
        var state = AgentFixture.snapshot()
        let long = String(repeating: "Original text and spacing   \n", count: 100) + "Final finding"
        state.agents[2].messages = [NativeMessage(id: "update", role: "assistant", text: long, status: "completed")]
        let snapshot = try PortfolioSnapshot(native: state, home: AgentFixture.home)
        let task = try #require(snapshot.tasks.first { $0.title == "Details" })
        #expect(task.latestChange == long)
        #expect(TaskFilter(search: "Final finding").matches(task))
        #expect(snapshot.attention.first?.taskKey == task.key)
    }

    @Test func decisionHistoryPreservesEveryStateButOnlyPendingQuestionsRequireAction() throws {
        var state = AgentFixture.snapshot()
        let target = state.agents[2].target
        state.questions = ["pending", "saved", "sent", "answered", "superseded", "unknown"].map {
            NativeQuestion(id: $0, target: target, kind: "question", text: "Include tax?", status: $0)
        }
        let snapshot = try PortfolioSnapshot(native: state, home: AgentFixture.home)
        let decisions = snapshot.tasks.flatMap(\.decisions)
        #expect(decisions.map(\.state) == ["pending", "saved", "sent", "answered", "superseded", "unknown"])
        #expect(decisions.filter(\.isOpen).map(\.state) == ["pending"])
        #expect(snapshot.attention.map(\.decision?.id) == ["pending"])
    }

    @Test func graphCardShowsProviderOrQueueAndKeepsTheExactTarget() throws {
        var state = AgentFixture.snapshot()
        let target = state.agents[2].target
        for count in 0...2 {
            let model = GraphModel(try PortfolioSnapshot(native: state, home: AgentFixture.home))
            let node = try #require(model.nodes.first { $0.hostAgent?.target == target })
            let placement = GraphLayout.Placement(id: node.id, parentID: nil, frame: .zero, visibleChildren: 0,
                                                  hiddenHistory: 0, collapsedDescendants: 0)
            let card = GraphCardContent(node, placement: placement)
            #expect(card.detail == (count == 0 ? "Claude" : "\(count) queued"))
            #expect(card.question)
            #expect(node.task?.nativeTarget == target)
            state.agents[2].queue.append(NativeQueueItem(id: "\(count)", text: "Review access", held: false))
        }
    }
}
