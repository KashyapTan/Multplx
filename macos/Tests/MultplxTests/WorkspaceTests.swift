import Foundation
import Testing
@testable import Multplx

@Test func projectFilterUsesIdentityAndSearchesArtifacts() throws {
    let task = try #require(PortfolioSnapshot.preview.tasks.first)
    #expect(TaskFilter(project: task.project.id, search: task.title.uppercased()).matches(task))
    #expect(!TaskFilter(project: "another-checkout").matches(task))
    let withFile = try #require(PortfolioSnapshot.preview.tasks.first { !$0.artifacts.isEmpty })
    #expect(TaskFilter(search: withFile.artifacts[0].title).matches(withFile))
}

@Test @MainActor func workspaceNeverTreatsAnUnboundNoticeAsAnAnswer() async throws {
    let workspace = Workspace(demo: true)
    let question = try #require(workspace.store.snapshot?.attention.first { $0.kind == .question })
    let changed = PortfolioAttention(id: question.id, taskKey: question.taskKey, title: question.title,
                                     text: "Another decision", kind: .question, decision: question.decision, url: nil)
    #expect(WorkspaceNotice.attention(changed).key != WorkspaceNotice.attention(question).key)
    await #expect(throws: (any Error).self) { try await workspace.answer(changed, "yes") }
    workspace.openNotice(task: question.taskKey)
    #expect(workspace.selected == question.taskKey)
    #expect(workspace.tab == .tasks)
    workspace.openNotice(task: nil)
    #expect(workspace.tab == .chat)
}

@Test @MainActor func workspaceScopesEvidenceToCurrentCatalogAndTarget() async throws {
    let peer = NativePortfolioPeer(source: "Verified report")
    let host = NativeHostStore(transport: peer)
    let store = PortfolioStore(host: host)
    await store.refresh()
    var file = try #require(store.snapshot?.artifacts.first)
    #expect(try await store.readArtifact(file) == "Verified report")
    file.evidenceID = "not-in-catalog"
    await #expect(throws: PortfolioError.self) { try await store.readArtifact(file) }
    #expect(await peer.calls == ["hello", "read_evidence"])
}
