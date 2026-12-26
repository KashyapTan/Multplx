import Metal
import SwiftUI
import Testing
@testable import Multplx

@Test func agentModalFollowsWindowAndScopesNestedAssignments() throws {
    let graph = GraphModel(try AgentFixture.portfolio())
    let root = try #require(graph.nodes.first)
    let coordinator = try #require(graph.nodes.first { $0.role == "Coordinator" })
    let worker = try #require(graph.nodes.first { $0.role == "Reviewer" })
    #expect(graph.assignments(for: root).map(\.taskID) == ["scope", "review"])
    #expect(graph.assignments(for: coordinator).map(\.taskID) == ["scope", "review"])
    #expect(graph.assignments(for: worker).map(\.taskID) == ["review"])
    #expect(graph.taskContext(for: root) == nil)
    #expect(graph.taskContext(for: worker)?.project.path == "/fixture/Apps/Storefront #7")
    let original = GraphAgentSelection(node: worker)
    let newer = GraphModel(try AgentFixture.portfolio(generation: 2))
    #expect(original.matches(worker))
    #expect(!original.matches(newer.byID[worker.id]))
    #expect(!original.matches(nil))
    for size in [CGSize(width: 500, height: 360), CGSize(width: 850, height: 540),
                 CGSize(width: 1240, height: 800), CGSize(width: 3440, height: 1440)] {
        for zoom in [0.8, 1.0, 1.3] {
            let logical = CGSize(width: size.width / zoom, height: size.height / zoom)
            let panel = GraphAgentSelection.size(in: logical)
            #expect(panel.width * zoom < size.width && panel.height * zoom < size.height)
            #expect(panel.width == min(720, floor(logical.width * 0.92)))
            #expect(panel.height == min(620, floor(logical.height * 0.92)))
        }
    }
}

extension NativeSessionTests {
    @Test @MainActor func agentModalCopiesTheExactWorkspacePathIntoAnIsolatedPasteboard() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let original = "/private/tmp/Long workspace Café #7/日本語/with spaces/"
        let view = HostedView(WorkspacePathButton(path: original, pasteboard: board), width: 44, height: 44)
        defer { view.close() }
        try await Task.sleep(for: .milliseconds(100))
        try view.click(CGPoint(x: 22, y: 22))
        try await view.wait(for: "path copied") { board.string(forType: .string) == original }
    }

    @Test @MainActor func agentModalPointerSelectionReachesEveryRoleInBothRenderers() async throws {
        let model = GraphModel(try AgentFixture.portfolio())
        let layout = GraphLayout(rootID: GraphModel.rootID, branches: model.nodes.map(\.branch))
        #expect(layout.placements.count == 4)
        var selected: [String] = []
        for atlas in [false, true] {
            if atlas && MTLCreateSystemDefaultDevice() == nil { continue }
            let viewport = GraphViewport(
                spatial: .constant(atlas), layout: layout, nodes: model.byID, selectedID: nil,
                focus: nil, footnote: nil, revealedHistory: [],
                onSelect: { if let id = $0 { selected.append(id) } },
                onSetBranchCollapsed: { _, _ in false }, onRevealHistory: { _ in }
            )
            let view = HostedView(viewport, width: 960, height: 720)
            defer { view.close() }
            if atlas {
                // A transparent window may stop receiving Metal drawables. Click
                // four distinct positions on the same fitted, rendered frame.
                try await view.wait(for: "Atlas frame") {
                    (view.views(GraphOrbitSurface.self).first?.renderer?.draws ?? 0) > 0
                }
            } else {
                try await view.wait(for: "Flat cards") { !view.views(NSButton.self).isEmpty }
            }
            let camera = GraphCamera.fit(layout.bounds, in: view.host.bounds.size)
            for node in model.nodes {
                let center: CGPoint
                if atlas {
                    let surface = try #require(view.views(GraphOrbitSurface.self).first)
                    let tree = try #require(surface.tree)
                    let key = try #require(tree.ids.firstIndex(of: node.id))
                    let projected = surface.projected(tree.positions[key])
                    #expect(surface.hit(projected) == key)
                    let local = CGPoint(x: CGFloat(projected.x), y: surface.bounds.height - CGFloat(projected.y))
                    center = surface.convert(local, to: view.host)
                } else {
                    let frame = try #require(layout[node.id]?.frame)
                    center = camera.viewportPoint(CGPoint(x: frame.midX, y: frame.midY))
                }
                try view.click(center)
                try await view.wait(for: "\(atlas ? "Atlas" : "Flat") click on \(node.title)") { selected.last == node.id }
            }
            #expect(selected.suffix(4) == model.nodes.map(\.id)[...])
        }
    }
}
