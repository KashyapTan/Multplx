import AppKit
import Testing
@testable import Multplx

@Test @MainActor func astraLoadsNativeArtworkForChatAndSidebar() throws {
    for name in ["messages-square", "workflow", "list-checks", "square-terminal", "square-pen", "panel-left",
                 "network", "history", "plus", "square-slash", "shield-check", "chart-pie", "clock-3", "files"] {
        let image = try #require(AstraResources.image("Icons/\(name).svg"))
        #expect(image.size == NSSize(width: 24, height: 24))
    }
    let root = AstraAvatar(role: "Orchestrator", id: GraphModel.rootID)
    #expect(root.asset == "orchestrator")
    let coordinator = AstraAvatar(role: "Coordinator", id: "team")
    let worker = AstraAvatar(role: "Implementer", id: "team")
    #expect(coordinator.asset.hasPrefix("coordinator-"))
    #expect(worker.asset.hasPrefix("worker-"))
    #expect(worker.asset == AstraAvatar(role: "Researcher", id: "team").asset)
    for avatar in [root, coordinator, worker] {
        let image = try #require(AstraResources.image("Agents/\(avatar.asset).png"))
        #expect(image.size.width == image.size.height)
    }
}

@Test func chatSidebarUsesProjectAndHierarchyWithoutDroppingNativeChildren() throws {
    let all = ChatSidebarRow.rows(snapshot: .preview, project: nil, collapsed: [])
    let parent = try #require(all.first { $0.node.task?.taskID == "commerce" })
    let nested = try #require(all.first { $0.node.task?.taskID == "checkout" })
    #expect(parent.expandable && parent.depth == 0 && nested.depth == 1)
    #expect(all.contains { $0.node.native != nil })
    let folded = ChatSidebarRow.rows(snapshot: .preview, project: nil, collapsed: [parent.id])
    #expect(!folded.contains { $0.id == nested.id })
    #expect(folded.contains { $0.id == parent.id && $0.expandable })
    let project = try #require(nested.node.task?.project.id)
    let filtered = ChatSidebarRow.rows(snapshot: .preview, project: project, collapsed: [])
    #expect(filtered.contains { $0.id == nested.id })
    #expect(filtered.compactMap { $0.node.task?.project.id }.allSatisfy { $0 == project })
    #expect(ChatSidebarRow.rows(snapshot: .preview, project: "missing", collapsed: []).isEmpty)
}
