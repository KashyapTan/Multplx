import AppKit
import SwiftUI
import Testing
@testable import Multplx

@Test @MainActor func astraLoadsNativeArtworkForChatAndSidebar() throws {
    for name in ["messages-square", "workflow", "list-checks", "square-terminal", "square-pen", "panel-left",
                 "coding-agent", "network", "history", "plus", "square-slash", "shield-check", "chart-pie", "clock-3", "files"] {
        let image = try #require(AstraResources.image("Icons/\(name).svg"))
        #expect(image.size == NSSize(width: 24, height: 24))
    }
    #expect(AppBrand.workspaceMark.size == NSSize(width: 768, height: 768))
    #expect(AppBrand.horizontal.size == NSSize(width: 3009, height: 672))
    let root = AstraAvatar(role: "Orchestrator", id: GraphModel.rootID)
    #expect(root.asset == "orchestrator")
    let siblings = PortfolioSnapshot.preview.tasks.filter { $0.ownerHome == "/sample/Commerce" }
    #expect(siblings.count == 2)
    #expect(Set(siblings.map { AstraAvatar(role: $0.role, id: $0.id).asset }).count == siblings.count)
    let coordinator = AstraAvatar(role: "Coordinator", id: "team")
    let worker = AstraAvatar(role: "Implementer", id: "team")
    #expect(coordinator.asset.hasPrefix("coordinator-"))
    #expect(worker.asset.hasPrefix("worker-"))
    #expect(worker.asset == AstraAvatar(role: "Researcher", id: "team").asset)
    for avatar in [root, coordinator, worker] {
        let image = try #require(AstraResources.image("Agents/\(avatar.asset).svg"))
        #expect(image.size.width == image.size.height)
    }
}

@Test @MainActor func workspaceBrandKeepsTheMarkAndLetteringVisibleAtDisplayScale() throws {
    for scheme in [ColorScheme.light, .dark] {
        for display: CGFloat in [1, 2] {
            for zoom: CGFloat in [0.8, 1, 1.3] {
                let scale = display * zoom
                let view = WorkspaceBrand(scope: "workspace")
                    .environment(\.colorScheme, scheme)
                    .environment(\.displayScale, scale)
                let renderer = ImageRenderer(content: view)
                renderer.scale = scale
                let image = try #require(renderer.cgImage)
                let width = AppBrand.horizontal.size.width * 28 / AppBrand.horizontal.size.height
                #expect(abs(CGFloat(image.width) - width * scale) <= 1)
                #expect(abs(CGFloat(image.height) - 28 * scale) <= 1)

                // Sample both parts of the SVG independently so a missing
                // icon, a lost wordmark or a blank template fails at any scale.
                let pixels = NSBitmapImageRep(cgImage: image)
                func ink(_ xs: Range<Int>) -> Int {
                    var count = 0
                    for x in xs {
                        for y in 0..<image.height {
                            guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.genericGray),
                                  color.alphaComponent > 0.5 else { continue }
                            if scheme == .dark ? color.whiteComponent > 0.8 : color.whiteComponent < 0.2 {
                                count += 1
                            }
                        }
                    }
                    return count
                }
                let split = image.width / 4
                #expect(ink(0..<split) > image.height)
                #expect(ink(split..<image.width) > image.width)
            }
        }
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

@Test func chatToolRunsKeepTheirOrderAndBoundaries() {
    let kinds: [ChatActivityEntry.Kind] = [.command, .tool, .command, .agent, .tool, .reasoning, .command]
    let entries = kinds.enumerated().map {
        ChatActivityEntry(id: String($0.offset), kind: $0.element, title: "Step", status: .completed)
    }
    let runs = ChatWorkRun.group(entries)
    #expect(runs.map(\.id) == ["0", "3", "4", "5", "6"])
    #expect(runs.first?.summary == "2 commands · 1 tool call")
    #expect(runs.flatMap(\.entries) == entries)
}

@Test @MainActor func sidebarArtworkIsDistinctAndScalesAsTemplateVectors() throws {
    let workers = (1...48).map { String(format: "worker-%02d", $0) }
    let coordinators = (1...16).map { String(format: "coordinator-%02d", $0) }
    var rasters = Set<Data>()
    for key in ["orchestrator"] + coordinators + workers {
        let vector = try #require(AstraResources.image("Agents/\(key).svg"))
        #expect(vector.size == NSSize(width: 24, height: 24))
        let pixels = try #require(vector.tiffRepresentation)
        #expect(rasters.insert(pixels).inserted)
    }
    #expect(rasters.count == 65)
    #expect(AppBrand.statusMark.isTemplate)
    #expect(AppBrand.attentionMark.isTemplate)
}

@Test @MainActor func secondaryPanelsHaveArtworkForAllSettingsAndActions() throws {
    let actions = ["activity", "arrow-up-right", "bell-off", "check", "chevron-right", "circle-alert",
                   "circle-check", "circle-dashed", "circle-dot", "circle-help", "circle-info", "command",
                   "git-pull-request", "history", "message-square", "minus", "plus", "power", "rotate-cw",
                   "scan", "shield-check", "square-terminal", "triangle-alert", "x"]
    for name in Set(SetupSection.allCases.map(\.icon) + actions) {
        let image = try #require(AstraResources.image("Icons/\(name).svg"))
        let side: CGFloat = ["credentials", "library", "skill", "server"].contains(name) ? 96 : 24
        #expect(image.size == NSSize(width: side, height: side), "Unexpected artwork size for \(name)")
    }
}

@Test @MainActor func primaryChatRoutesResetOnlyExplicitRecipientChanges() throws {
    let workspace = Workspace(demo: true)
    let preview = try #require(PortfolioSnapshot.preview.tasks.first)
    let unbound = workspace.chatSelection.select(WorkerChatTarget(task: preview, statePath: nil))
    #expect(!unbound)
    let task = try #require(AgentFixture.portfolio().tasks.first)
    let target = WorkerChatTarget(task: task, statePath: nil)
    let selected = workspace.chatSelection.select(target)
    #expect(selected)
    workspace.openNotice(task: task.id)
    #expect(workspace.tab == .tasks)
    workspace.tab = .chat
    #expect(workspace.chatSelection.selectedWorker?.id == target.id)
    workspace.resumeConversation(in: .codex)
    #expect(workspace.chatSelection.selectedWorker?.id == target.id)
    workspace.showPrimaryChat()
    #expect(workspace.chatSelection.selectedWorker == nil)
    #expect(workspace.chatSelection.worker == nil)

    let selectedAgain = workspace.chatSelection.select(target)
    #expect(selectedAgain)
    workspace.tab = .agents
    workspace.openNotice(task: nil)
    #expect(workspace.tab == .chat)
    #expect(workspace.chatSelection.selectedWorker == nil)
}

@Test @MainActor func primaryPromptPreservesWorkerDraftAndOriginalRecipient() throws {
    let workspace = Workspace(demo: true)
    let tasks = try AgentFixture.portfolio().tasks
    let first = WorkerChatTarget(task: try #require(tasks.first), statePath: "/original")
    let other = WorkerChatTarget(task: try #require(tasks.dropFirst().first), statePath: nil)
    let selected = workspace.chatSelection.select(first)
    #expect(selected)
    workspace.chatSelection.hasWorkerDraft = true
    workspace.openNotice(task: nil)
    #expect(workspace.chatSelection.selectedWorker == nil)
    #expect(workspace.chatSelection.worker == nil)
    #expect(workspace.chatSelection.interruptedWorker?.id == first.id)
    #expect(workspace.chatSelection.interruptedWorker?.task.nativeTarget == first.task.nativeTarget)
    #expect(workspace.chatSelection.interruptedWorker?.statePath == "/original")
    #expect(workspace.chatSelection.hasWorkerDraft)
    let switched = workspace.chatSelection.select(other)
    #expect(!switched)
    #expect(workspace.chatSelection.selectedWorker == nil)
    let returned = workspace.chatSelection.select(WorkerChatTarget(task: first.task, statePath: "/changed"))
    #expect(returned)
    #expect(workspace.chatSelection.selectedWorker?.statePath == "/original")
    #expect(workspace.chatSelection.interruptedWorker == nil)
    workspace.chatSelection.hasWorkerDraft = false
    let switchedAfterClearingDraft = workspace.chatSelection.select(other)
    #expect(switchedAfterClearingDraft)
    #expect(workspace.chatSelection.selectedWorker?.id == other.id)
}
