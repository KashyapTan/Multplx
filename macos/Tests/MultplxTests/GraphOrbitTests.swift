import AppKit
import Metal
import Testing
import simd

@testable import Multplx

private func hierarchy(_ count: Int) -> GraphLayout {
    let branches = (1..<count).map { index in
        let parent = index % 7 == 0 ? 0 : index / 7 * 7 + [0, 0, 0, 2, 0, 4, 4][index % 7]
        return GraphLayout.Branch(id: String(index), parentID: String(parent), isHistorical: false)
    }
    return GraphLayout(rootID: "0", branches: branches)
}

@Test func graphOrbitPacksRealTreeEdgesAndRetainsVisibleOrder() {
    for count in [1, 7, 63, 126, 252, 512] {
        let layout = hierarchy(count)
        let tree = GraphOrbitLayout(layout)
        #expect(tree.positions == GraphOrbitLayout(layout).positions)
        #expect(tree.ids == layout.placements.map(\.id))
        var closest = Float.infinity
        var rootDistances: [Float] = []
        for i in tree.ids.indices.dropFirst() {
            let p = tree.parents[i]
            #expect(tree.ids[p] == layout.placements[i].parentID)
            #expect(tree.positions[i].y + 104 < tree.positions[0].y)
            if p == 0 { rootDistances.append(length(tree.positions[i] - tree.positions[p])) }
            for j in 0..<i {
                let delta = abs(tree.positions[i] - tree.positions[j])
                closest = min(closest, length(delta))
            }
        }
        #expect(closest >= 75)
        if count == 126 {
            #expect(rootDistances.count == 20)
            #expect(rootDistances.reduce(0, +) / 20 < 720)
            #expect(rootDistances.max()! < 980)
        }
    }
}

@Test func graphOrbitUsesRepairedEdgesAndRespectsBranchFilters() {
    let branches: [GraphLayout.Branch] = [
        .init(id: "a", parentID: "b", isHistorical: false),
        .init(id: "b", parentID: "a", isHistorical: false),
        .init(id: "history", parentID: "a", isHistorical: true),
        .init(id: "unknown", parentID: "missing", isHistorical: false),
    ]
    func projected(_ collapsed: Set<String>, _ history: Set<String>) -> GraphOrbitLayout {
        GraphOrbitLayout(
            GraphLayout(rootID: "root", branches: branches, revealedHistory: history, collapsed: collapsed))
    }
    #expect(projected([], []).ids == ["root", "unknown", "a", "b"])
    #expect(projected([], ["a"]).parents == [-1, 0, 0, 2, 2])
    #expect(projected(["a"], ["a"]).ids == ["root", "unknown", "a"])
}

@Test @MainActor func graphOrbitBudgetAndFallbackKeepEveryAgentReachable() {
    let count = GraphOrbitSurface.maximumCards
    let tree = GraphOrbitLayout(hierarchy(count))
    for n in [150, 151, count] {
        let scale = GraphAtlasPainter.resolution(n)
        let tileBytes = n * 240 * 80 * scale * scale * 2
        #expect(tileBytes < 24 * 1024 * 1024)
    }
    #expect(tree.ids.count == count)
    let tooMany = hierarchy(count + 1)
    #expect(tooMany.placements.count == count + 1)
    let root = GraphModel(.preview).nodes[0]
    let cards = tooMany.placements.map { GraphCardContent(root, placement: $0) }
    let view = GraphOrbitSurface(frame: .zero)
    view.update(layout: tooMany, cards: cards, dark: true, selectedID: nil, focus: nil)
    #expect(view.renderer == nil)
    #expect(view.tree == nil)
}

@Test @MainActor func graphOrbitUpdatesOnlyChangedContentAndStopsOnHide() throws {
    _ = NSApplication.shared
    guard MTLCreateSystemDefaultDevice() != nil else { return }
    let model = GraphModel(.preview)
    let layout = GraphLayout(rootID: GraphModel.rootID, branches: model.nodes.map(\.branch))
    let cards = layout.placements.map { GraphCardContent(model.byID[$0.id]!, placement: $0) }
    let surface = GraphOrbitSurface(frame: CGRect(x: 0, y: 0, width: 1240, height: 678))
    #expect(surface.renderer == nil)
    surface.update(layout: layout, cards: cards, dark: true, selectedID: nil, focus: nil)
    let renderer = try #require(surface.renderer)
    #expect(renderer.uploads == cards.count)
    #expect(surface.link == nil)
    let id = layout.placements[1].id
    surface.update(layout: layout, cards: cards, dark: true, selectedID: id, focus: nil)
    #expect(renderer.uploads == cards.count)
    var changed = cards
    changed[1] = cards[0]
    surface.update(layout: layout, cards: changed, dark: true, selectedID: id, focus: nil)
    #expect(renderer.uploads == cards.count + 1)
    surface.update(layout: layout, cards: cards, dark: false, selectedID: id, focus: nil)
    #expect(renderer.uploads == cards.count + 2)
    let scene = try #require(renderer.painter.scene)
    let node = surface.tree.positions[0]
    let anchor = surface.projected(node)
    let camera = GraphUniforms(
        orientation: surface.rotation.vector, frame: .init(1240, 678, surface.pan.x, surface.pan.y + 12),
        view: .init(1600, surface.scale, 2, 0), options: .init(-1, 1, Float(cards.count), 0))
    scene.project(camera, cards, Array(repeating: 160, count: cards.count))
    #expect(scene.activePath.contains(0))
    #expect(scene.activePath.contains(1))
    #expect(scene.labelIDs.contains(1))
    #expect(surface.hit(anchor) == 0)
    surface.zoom(1.3, at: anchor)
    #expect(length(surface.projected(node) - anchor) < 0.001)
    let before = surface.tree.positions
    let rotation = surface.rotation
    surface.orbit(anchor, anchor + SIMD2(100, 70), 1 / 60)
    #expect(surface.rotation != rotation)
    #expect(surface.tree.positions == before)
    surface.suspend()
    #expect(surface.renderer == nil)
    #expect(renderer.canvas.superlayer == nil)
    #expect(surface.link == nil)
}

@Test func graphHoverDimsTheGlyphWithoutResizingItOrChangingSelection() throws {
    let model = GraphModel(.preview)
    let layout = GraphLayout(rootID: GraphModel.rootID, branches: model.nodes.map(\.branch))
    let cards = layout.placements.map { GraphCardContent(model.byID[$0.id]!, placement: $0) }
    let scene = GraphAtlasScene(GraphOrbitLayout(layout))
    var camera = GraphUniforms(orientation: .init(0, 0, 0, 1), frame: .init(1240, 678, 0, 0),
                               view: .init(1600, 1, 2, 0), options: .init(-1, 1, Float(cards.count), 1))
    func draw() throws -> Float {
        scene.project(camera, cards, Array(repeating: 175, count: cards.count))
        return try #require(scene.items.first { $0.params.x == 4 && $0.params.w == 0 && $0.data.x == 180 }).params.z
    }
    let normal = try draw()
    let path = scene.activePath
    let radii = scene.points.map(\.r)
    camera.options.x = 0
    let hovered = try draw()
    #expect(hovered > 0 && hovered < normal)
    #expect(scene.points.map(\.r) == radii && scene.activePath == path)
    camera.view.w = 1
    let contrasted = try draw()
    #expect(hovered < contrasted && contrasted < normal)
}

@Test func graphAtlasKeepsLabelsSeparateAndTracesOnlyTheSelectedPath() {
    let model = GraphModel(.preview)
    let layout = GraphLayout(rootID: GraphModel.rootID, branches: model.nodes.map(\.branch))
    let cards = layout.placements.map { GraphCardContent(model.byID[$0.id]!, placement: $0) }
    let tree = GraphOrbitLayout(layout)
    let scene = GraphAtlasScene(tree)
    for frame in 0..<24 {
        let idx = frame % cards.count
        let rotation = simd_quatf(angle: Float(frame) * .pi / 12, axis: normalize(SIMD3<Float>(1, 2, 3)))
        let p = rotation.act(tree.positions[idx])
        let pan = -SIMD2(p.x, p.y) * 0.81 / (1 - p.z / 1600)
        let camera = GraphUniforms(orientation: rotation.vector, frame: .init(1240, 678, pan.x, pan.y),
                                   view: .init(1600, 0.81, 2, 0), options: .init(-1, Float(idx), Float(cards.count), 1))
        scene.project(camera, cards, Array(repeating: 175, count: cards.count))
        #expect(scene.labelIDs.contains(idx))
        var path = Set<Int>()
        var current = idx
        while current >= 0 {
            path.insert(current)
            current = tree.parents[current]
        }
        #expect(scene.activePath == path)
        let masks = scene.items.filter { $0.params.x == 5 }
        #expect(masks.count == scene.labelBoxes.count)
        for (mask, box) in zip(masks, scene.labelBoxes) {
            #expect(mask.rect.x == box.p.x && mask.rect.y == box.p.y)
            #expect(mask.rect.z >= box.h.x + 12 && mask.rect.w >= box.h.y + 12)
        }
        for (offset, box) in scene.labelBoxes.enumerated() {
            #expect(!scene.labelBoxes.prefix(offset).contains { box.intersects($0) })
        }
    }
}
