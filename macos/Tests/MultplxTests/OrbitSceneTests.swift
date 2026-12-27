import AppKit
import SwiftUI
import Testing
import simd

@testable import Multplx

private func orbitScene(_ count: Int, flat: Bool = false) -> OrbitScene {
    let branches = (1..<(count + 1)).map { i -> GraphLayout.Branch in
        let start = ((i - 1) / 8) * 8 + 1
        let parent = flat || i == start ? 0 : i == start + 2 ? i - 1 : start
        return .init(id: String(i), parentID: String(parent), isHistorical: false)
    }
    return OrbitScene(layout: GraphLayout(rootID: "0", branches: branches), branches: branches)
}

@Test func orbitSceneScalesAndPicksFromTheRenderedProjection() {
    for count in [0, 1, 5, 12, 20, 30, 50, 100] {
        for flat in [true, false] {
            let scene = orbitScene(count, flat: flat)
            #expect(scene.bodies.count == count + 1)
            for size in [CGSize(width: 620, height: 265), CGSize(width: 1230, height: 640)] {
                var camera = OrbitCamera()
                for tick in 0..<8 {
                    let points = scene.project(at: Double(tick * 12), camera: camera, size: size)
                    #expect(points.first?.center == OrbitScene.Point(size.width / 2, size.height / 2))
                    #expect(points.allSatisfy { $0.radius >= 3.5 && $0.radius <= 22 })
                    #expect(points.allSatisfy { CGRect(origin: .zero, size: size).contains($0.center.cg) })
                    #expect(points.indices.allSatisfy { OrbitScene.hit(points[$0].center, in: points) == $0 })
                    #expect(OrbitScene.hit(.zero, in: points) == nil)
                    camera.turn(.init(35, -16))
                }
            }
        }
    }
}

@Test func orbitSceneComposesRealParentOffsetsAndRepairsReachabilityOnly() throws {
    let branches: [GraphLayout.Branch] = [
        .init(id: "a", parentID: "b", isHistorical: false),
        .init(id: "b", parentID: "a", isHistorical: false),
        .init(id: "b", parentID: "other", isHistorical: false),
        .init(id: "other", parentID: "unknown", isHistorical: false),
        .init(id: "self", parentID: "self", isHistorical: false)
    ]
    let layout = GraphLayout(rootID: "home", branches: branches)
    let repaired = OrbitScene(layout: layout, branches: branches)
    #expect(Set(repaired.bodies.map(\.id)) == ["home", "a", "b", "other", "self"])
    #expect(repaired.bodies.compactMap(\.parent).count == 1)
    let b = try #require(repaired.indices["b"])
    #expect(repaired.bodies[b].parent == repaired.indices["a"])
    #expect(repaired.path(to: b).count == 2)

    let scene = orbitScene(12)
    let leaf = try #require(scene.indices["3"])
    let middle = try #require(scene.indices["2"])
    let first = try #require(scene.indices["1"])
    #expect(scene.path(to: leaf) == [0, first, middle, leaf])
    #expect(scene.bodies[first].speed < scene.bodies[middle].speed)
    #expect(scene.bodies[middle].speed < scene.bodies[leaf].speed)
    let size = CGSize(width: 960, height: 640)
    for t in [0.0, 22, 225] {
        let camera = OrbitCamera()
        let positions = scene.project(at: t, camera: camera, size: size)
        let total = scene.path(to: leaf).reduce(OrbitCamera.Vector.zero) { $0 + scene.bodies[$1].offset(at: t) }
        #expect(abs(positions[leaf].z - camera.orientation.act(total).z) < 0.00001)
        #expect(positions[leaf].z != positions[first].z)
    }
}

@Test func orbitSceneUsesScopedFiltersAndSearch() throws {
    let model = GraphModel(try AgentFixture.portfolio())
    let scope = PortfolioTask.key(for: AgentFixture.target("scope"))
    let leaf = PortfolioTask.key(for: AgentFixture.target("leaf"))
    #expect(OrbitFilters.matches(model, query: " DeTAils  ").map(\.id) == [leaf])
    #expect(OrbitFilters.matches(model, query: " ").count == model.nodes.count)
    #expect(OrbitFilters.matches(model, query: "unknown-id-42").isEmpty)
    let scoped = OrbitFilters(scope: scope).scene(model)
    #expect(scoped.bodies.map(\.id) == [scope, leaf])
    #expect(scoped.bodies.last?.parent == 0)
    #expect(OrbitFilters(collapsed: [scope]).scene(model).indices[leaf] == nil)
    #expect(OrbitFilters(scope: "gone").scene(model).bodies.count == model.nodes.count)
    var missingOwner = AgentFixture.snapshot()
    missingOwner.agents[2].parentID = "not-present"
    let partial = GraphModel(try PortfolioSnapshot(native: missingOwner, home: AgentFixture.home))
    let detached = OrbitFilters().scene(partial)
    let index = try #require(detached.indices[leaf])
    #expect(detached.bodies[index].parent == nil)
    #expect(OrbitFilters(scope: scope).scene(partial).indices[leaf] == nil)
    let sample = GraphModel(.preview)
    #expect(OrbitFilters(includeHistory: false).scene(sample).bodies.count < sample.nodes.count)
}

@Test func orbitCameraZoomRemainsAnchoredAndClockExcludesSuspendedTime() throws {
    let scene = orbitScene(10)
    let size = CGSize(width: 950, height: 540)
    var camera = OrbitCamera()
    let first = scene.project(at: 0, camera: camera, size: size)
    let focus = first[1].center
    camera.magnify(1.8, around: focus - first[0].center)
    #expect(length(scene.project(at: 0, camera: camera, size: size)[1].center - focus) < 0.0001)
    camera.magnify(.nan)
    camera.magnify(-1)
    #expect(camera.zoom == 1.8)
    camera.magnify(100)
    #expect(camera.zoom == 4)
    camera.magnify(0.001)
    #expect(camera.zoom == 0.5)
    camera.yaw = .pi / 2
    #expect(camera.angle == 3)
    camera.yaw = -.pi / 2
    #expect(camera.angle == -3)
    var clock = OrbitClock()
    clock.tick(1)
    clock.tick(1.0625)
    #expect(clock.time == 0.0625)
    clock.pause()
    clock.tick(10000)
    #expect(clock.time == 0.0625)
    clock.tick(10000.0625)
    #expect(clock.time == 0.125)
    clock.tick(10002)
    #expect(abs(clock.time - 0.225) < 0.00001)
}

@Test func orbitPressCannotRetargetToReplacedAgentOrReenterAfterDrag() throws {
    let initial = GraphModel(try AgentFixture.portfolio())
    let updated = GraphModel(try AgentFixture.portfolio(generation: 3))
    let leafID = PortfolioTask.key(for: AgentFixture.target("leaf"))
    let leaf = try #require(initial.byID[leafID])
    let next = try #require(updated.byID[leafID])
    var press = OrbitPress(origin: .zero, identity: .init(leaf), camera: OrbitCamera())
    #expect(press.accepts(.zero, leaf))
    #expect(!press.accepts(.zero, next))
    #expect(!press.accepts(.zero, nil))
    #expect(!press.accepts(.zero, initial.nodes.first))
    #expect(press.update(.init(2, 2)) == nil)
    #expect(press.update(.init(0, 4)) != nil)
    #expect(press.update(.zero) == .zero)
    #expect(!press.accepts(.zero, leaf))
}

extension NativeSessionTests {
    @Test @MainActor func orbitGraphKeyboardAndCameraStateSurviveRefreshAndPause() throws {
        _ = NSApplication.shared
        let model = GraphModel(try AgentFixture.portfolio())
        let scene = OrbitFilters().scene(model)
        let surface = OrbitSurface(frame: CGRect(x: 0, y: 0, width: 940, height: 560))
        defer { surface.stop() }
        var opened = [String]()
        surface.open = { opened.append($0.id) }
        func update(paused: Bool = false, reduced: Bool = false, focus: GraphFocusRequest? = nil, reset: Int = 0) {
            surface.update(model: model, scene: scene, paused: paused, reduced: reduced, focus: focus, resetSequence: reset)
        }
        func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
            surface.keyDown(with: event)
        }
        update()
        #expect(surface.wantsMotion)
        #expect(surface.link == nil)
        try key(125)
        #expect(surface.selected == scene.bodies[1].id)
        #expect(!surface.wantsMotion)
        try key(126)
        try key(36)
        try key(124)
        try key(36)
        #expect(opened == [GraphModel.rootID, scene.bodies[1].id])
        try key(123)
        try key(53)
        #expect(surface.selected == nil)
        try key(124, .option)
        try key(126, .option)
        try key(24)
        let yaw = surface.camera.yaw
        #expect(yaw != 0 && surface.camera.pitch != 0 && surface.camera.zoom > 1)
        update(paused: true)
        #expect(!surface.wantsMotion && !surface.acceptsFirstResponder)
        update(reduced: true)
        #expect(!surface.wantsMotion && surface.acceptsFirstResponder)
        update()
        #expect(surface.camera.yaw == yaw && surface.wantsMotion)
        try key(27)
        try key(15)
        #expect(surface.camera.zoom == 1 && surface.camera.pitch == 0)
        let request = GraphFocusRequest(nodeID: scene.bodies[1].id, sequence: 1)
        update(focus: request)
        #expect(surface.selected == request.nodeID)
        #expect(length(surface.points[1].center - OrbitScene.Point(470, 280)) < 0.001)
        try key(24)
        update(focus: request)
        #expect(surface.camera.zoom > 1)
        update(reset: 1)
        #expect(surface.selected == nil && surface.camera.zoom == 1 && surface.camera.pan == .zero)
        #expect(surface.points[0].center == OrbitScene.Point(470, 280))
        let leafID = PortfolioTask.key(for: AgentFixture.target("leaf"))
        update(focus: GraphFocusRequest(nodeID: leafID, sequence: 2), reset: 1)
        let replaced = GraphModel(try AgentFixture.portfolio(generation: 2))
        surface.update(model: replaced, scene: OrbitFilters().scene(replaced), paused: false, reduced: false,
                       focus: nil, resetSequence: 1)
        try key(36)
        #expect(surface.selected == nil && opened.count == 2)
    }

    @Test @MainActor func orbitGraphNativeHitCentersHoverDragAndDoubleClick() async throws {
        let snapshot = try AgentFixture.portfolio()
        var opened = [String]()
        let graph = OrbitGraph(snapshot: snapshot, paused: false, findAgent: .constant(false)) { opened.append($0.id) }
        let view = HostedView(graph.background { OrbitStarfield() })
        defer { view.close() }
        try await view.wait(for: "agent orbit surface") { !view.views(OrbitSurface.self).isEmpty }
        let surface = try #require(view.views(OrbitSurface.self).first)
        let scene = try #require(surface.scene)
        let model = GraphModel(snapshot)
        surface.update(model: model, scene: scene, paused: false, reduced: false, focus: nil, resetSequence: 0)
        func mouse(_ type: NSEvent.EventType, _ point: OrbitScene.Point, _ flags: NSEvent.ModifierFlags = [],
                   count: Int = 1) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: surface.convert(point.cg, to: nil), modifierFlags: flags, timestamp: 1,
                windowNumber: view.window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1))
        }
        #expect(surface.points.count == model.nodes.count)
        for (index, point) in surface.points.enumerated() {
            let event = try mouse(.mouseMoved, point.center)
            surface.mouseEntered(with: event)
            #expect(!surface.wantsMotion)
            #expect(surface.hit(point.center) == index)
            let image = try #require(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
            surface.cacheDisplay(in: surface.bounds, to: image)
            #expect(image.pixelsWide >= Int(surface.bounds.width))
            surface.mouseDown(with: try mouse(.leftMouseDown, point.center))
            surface.mouseUp(with: try mouse(.leftMouseUp, point.center))
            #expect(opened.last == scene.bodies[index].id)
            surface.mouseExited(with: event)
            #expect(surface.wantsMotion)
        }
        let leaf = try #require(scene.indices[PortfolioTask.key(for: AgentFixture.target("leaf"))])
        #expect(surface.hit(surface.points[leaf].badge) == leaf)
        surface.updateTrackingAreas()
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                         wheel1: 5, wheel2: 1, wheel3: 0))
        let scroll = try #require(NSEvent(cgEvent: wheel))
        surface.scrollWheel(with: scroll)
        #expect(surface.camera.zoom > 1)
        wheel.flags = .maskShift
        surface.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))
        #expect(surface.camera.pan != .zero)
        surface.reset()
        let origin = surface.points[0].center
        let end = origin + OrbitScene.Point(55, 32)
        for flags: NSEvent.ModifierFlags in [[], .shift] {
            surface.mouseDown(with: try mouse(.leftMouseDown, origin, flags))
            surface.mouseDragged(with: try mouse(.leftMouseDragged, end, flags))
            surface.mouseUp(with: try mouse(.leftMouseUp, end, flags))
        }
        #expect(surface.camera.pan != .zero && surface.camera.pitch != 0)
        #expect(opened.count == scene.bodies.count)
        surface.mouseDown(with: try mouse(.leftMouseDown, .zero, count: 2))
        surface.mouseUp(with: try mouse(.leftMouseUp, .zero, count: 2))
        #expect(surface.camera.pan == .zero && surface.camera.pitch == 0)
        surface.isHidden = true
        #expect(surface.link == nil)
        surface.isHidden = false
        #expect(surface.points.count == scene.bodies.count)
    }
}

extension NativeSessionTests {
    @Test @MainActor func orbitGraphFinderActivatesOnlyTheChosenRowAndKeepsFiltersLocal() async throws {
        let model = GraphModel(try AgentFixture.portfolio())
        var presented = true
        var opened = [GraphNode]()
        let finder = OrbitFinder(model: model,
                                  presented: Binding(get: { presented }, set: { presented = $0 })) {
            opened.append($0)
        }
        let view = HostedView(finder, width: 410, height: 420)
        defer { view.close() }
        try await view.wait(for: "finder contents") { !view.views(NSScrollView.self).isEmpty }
        let scroll = try #require(view.views(NSScrollView.self).first)
        let rect = scroll.convert(scroll.bounds, to: view.host)
        #expect(rect.height >= 170)
        let row = try #require(model.nodes.firstIndex { $0.hostAgent?.target == AgentFixture.target("leaf") })
        // Even the trailing status, previously outside the row's action,
        // opens this exact conversation.
        let point = CGPoint(x: rect.maxX - 44, y: rect.minY + CGFloat(row * 44 + 20))
        try view.click(point)
        try await view.wait(for: "agent selected") { !opened.isEmpty }
        #expect(opened.map { $0.hostAgent?.target } == [AgentFixture.target("leaf")])
        #expect(!presented)
    }

    @Test @MainActor func orbitGraphPreservesPixelDetailAtRetinaAndZoomedScales() throws {
        let retina = CGAffineTransform(scaleX: 2, y: -2).rotated(by: 0.31)
        #expect(!OrbitPainter.needsFullResolution(diameter: 35, transform: retina))
        #expect(OrbitPainter.needsFullResolution(diameter: 49, transform: retina))
        #expect(!OrbitPainter.needsFullResolution(diameter: 49, transform: .identity))
        #expect(OrbitPainter.needsFullResolution(diameter: 35, transform: retina.scaledBy(x: 1.5, y: 1.5)))
        for angle in [-3, 0, 3] {
            let large = try #require(OrbitCatalog.image(index: 1, angle: angle, large: true))
            let thumbnail = try #require(OrbitCatalog.image(index: 1, angle: angle))
            let fullImage = try #require(large.cgImage(forProposedRect: nil, context: nil, hints: nil))
            let smallImage = try #require(thumbnail.cgImage(forProposedRect: nil, context: nil, hints: nil))
            #expect(fullImage.width == (angle == 0 ? 400 : 320))
            #expect(smallImage.width == 96 && smallImage.height == 96)
        }
    }
}

@Test func orbitSceneWideAndDeepBranchesStayReachableWithoutSyntheticOwners() throws {
    for chain in [false, true] {
        let branches = (1...100).map { i -> GraphLayout.Branch in
            let previous = i - 1
            let parent = chain ? previous : min(1, previous)
            return GraphLayout.Branch(id: String(i), parentID: String(parent), isHistorical: false)
        }
        let scene = OrbitScene(layout: GraphLayout(rootID: "0", branches: branches), branches: branches)
        #expect(scene.bodies.count == 101)
        if chain {
            #expect(scene.bodies.last?.depth == 100)
            #expect(scene.path(to: 100).count == 101)
            #expect(scene.bodies[100].speed > scene.bodies[99].speed)
        } else {
            #expect(scene.children[1].count == 99)
            #expect(scene.bodies.dropFirst(2).allSatisfy { $0.parent == 1 })
        }
        let size = CGSize(width: 960, height: 570)
        for tick in 0..<12 {
            let points = scene.project(at: Double(tick * 20), camera: OrbitCamera(), size: size)
            #expect(points.indices.allSatisfy { OrbitScene.hit(points[$0].center, in: points) == $0 })
            if !chain {
                for (i, point) in points.enumerated() {
                    let separated = points[..<i].allSatisfy { other in
                        let distance = length(other.center - point.center)
                        return distance > other.radius + point.radius
                    }
                    #expect(separated, "Overlap at body \(i), tick \(tick)")
                }
            }
        }
    }
}

extension NativeSessionTests {
    @Test @MainActor func orbitGraphDoesNotEraseItsWorkspaceOrCutHolesBehindSprites() async throws {
        let snapshot = try AgentFixture.portfolio()
        let graph = OrbitGraph(snapshot: snapshot, paused: true, findAgent: .constant(false)) { _ in }
        let view = HostedView(graph.padding(.vertical, 44).background(Color.red), width: 750, height: 540)
        defer { view.close() }
        try await view.wait(for: "mounted graph") { !view.views(OrbitSurface.self).isEmpty }
        let surface = try #require(view.views(OrbitSurface.self).first)
        #expect(surface.clipsToBounds && surface.wantsLayer)
        let representation = try #require(view.host.bitmapImageRepForCachingDisplay(in: view.host.bounds))
        view.host.cacheDisplay(in: view.host.bounds, to: representation)
        let width = representation.pixelsWide
        let height = representation.pixelsHigh
        for y in [10, height / 2, height - 10] {
            let color = try #require(representation.colorAt(x: 10, y: y)?.usingColorSpace(.deviceRGB))
            #expect(color.alphaComponent > 0.99 && color.redComponent > 0.9)
        }
        // Exercise the same edge pass in a shared nontransparent destination.
        let bitmap = try #require(NSGraphicsContext(bitmapImageRep: representation))
        let context = bitmap.cgContext
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let scene = try #require(surface.scene)
        OrbitPainter.links(context, scene: scene, points: surface.points, focus: 0)
        for point in surface.points {
            let color = try #require(representation.colorAt(x: Int(point.center.x), y: Int(point.center.y)))
            #expect(color.alphaComponent == 1)
        }
    }
}

extension NativeSessionTests {
    @Test @MainActor func orbitGraphAccessibilityButtonsTrackProjectionAndRefuseStalePresses() async throws {
        let snapshot = try AgentFixture.portfolio()
        var opened = [GraphNode]()
        let graph = OrbitGraph(snapshot: snapshot, paused: false, findAgent: .constant(false)) { opened.append($0) }
        let view = HostedView(graph)
        defer { view.close() }
        try await view.wait(for: "accessible scene") { !view.views(OrbitSurface.self).isEmpty }
        let surface = try #require(view.views(OrbitSurface.self).first)
        let model = GraphModel(snapshot)
        let scene = OrbitFilters().scene(model)
        surface.update(model: model, scene: scene, paused: false, reduced: false, focus: nil, resetSequence: 0)
        #expect(surface.accessibilityIdentifier() == "orbit-graph")
        #expect(surface.accessibilityValue() as? String == "100%")
        let buttons = try #require(surface.accessibilityChildren() as? [NSAccessibilityElement])
        #expect(buttons.count == scene.bodies.count)
        let leaf = try #require(scene.indices[PortfolioTask.key(for: AgentFixture.target("leaf"))])
        let button = buttons[leaf]
        #expect(button.accessibilityIdentifier() == "orbit-node-\(scene.bodies[leaf].id)")
        #expect(button.accessibilityLabel()?.contains("Reports to Launch") == true)
        button.setAccessibilityFocused(true)
        #expect(!surface.wantsMotion)
        let first = button.accessibilityFrame()
        let screen = view.window.convertPoint(toScreen: surface.convert(surface.points[leaf].center.cg, to: nil))
        #expect(first.contains(screen))
        #expect(button.accessibilityPerformPress())
        #expect(opened.first?.hostAgent?.target == AgentFixture.target("leaf"))
        button.setAccessibilityFocused(false)
        #expect(surface.wantsMotion)
        surface.keyDown(with: try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: "+", charactersIgnoringModifiers: "+",
            isARepeat: false, keyCode: 24)))
        #expect(surface.accessibilityValue() as? String == "117%")
        #expect(button.accessibilityFrame() != first)
        surface.update(model: model, scene: scene, paused: true, reduced: false, focus: nil, resetSequence: 0)
        #expect(!button.accessibilityPerformPress())
        let updated = GraphModel(try AgentFixture.portfolio(generation: 2))
        surface.update(model: updated, scene: OrbitFilters().scene(updated), paused: false, reduced: false,
                       focus: nil, resetSequence: 0)
        #expect(!button.accessibilityPerformPress())
        #expect(button.accessibilityFrame() == .zero)
        #expect(opened.count == 1)
    }
}

extension NativeSessionTests {
    @Test @MainActor func orbitGraphFallbackHorizonHasOpaqueCenterAndTransparentFringe() throws {
        _ = NSApplication.shared
        for (radius, scale) in [(30.0, 1.0), (15.0, 2.0), (19.5, 2.0), (40.0, 1.0)] {
            let expected = try #require(OrbitCatalog.horizonImage(radius: radius, pixelScale: scale))
            let transform = CGAffineTransform(scaleX: scale, y: -scale)
            #expect(OrbitPainter.centerImage(radius: radius, transform: transform) === expected)
        }
        let image = try #require(OrbitPainter.horizon.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(image.width * 2 == image.height * 3)
        let bitmap = NSBitmapImageRep(cgImage: image)
        let center = try #require(bitmap.colorAt(x: image.width / 2, y: image.height / 2))
        let rim = try #require(bitmap.colorAt(x: image.width / 3, y: image.height / 2))
        let edge = try #require(bitmap.colorAt(x: 0, y: 0))
        #expect(center.alphaComponent == 1 && center.redComponent == 0)
        #expect(rim.alphaComponent > 0.75 && rim.redComponent > 0.9)
        #expect(edge.alphaComponent == 0)
    }
}

extension NativeSessionTests {
    @Test @MainActor func orbitGraphReusesFilteredTexturesWithoutMixingAnglesOrModels() throws {
        // NSCache may discard even the most recent insertion under memory
        // pressure. Control residency here while exercising the real cache keys.
        final class RetainedTextures: NSCache<NSString, CGImage> {
            var entries: [NSString: CGImage] = [:]
            override func object(forKey key: NSString) -> CGImage? { entries[key] }
            override func setObject(_ image: CGImage, forKey key: NSString, cost: Int) { entries[key] = image }
        }

        let cache = RetainedTextures()
        let neutral = try #require(OrbitPainter.texture(index: 1, angle: 0, pixels: 33, cache: cache))
        #expect(neutral.width == 40 && neutral.height == 40)
        #expect(OrbitPainter.texture(index: 1, angle: 0, pixels: 36, cache: cache) === neutral)
        let turned = try #require(OrbitPainter.texture(index: 1, angle: 1, pixels: 33, cache: cache))
        let other = try #require(OrbitPainter.texture(index: 2, angle: 0, pixels: 33, cache: cache))
        #expect(neutral !== turned && neutral !== other)

        cache.entries.removeAll()
        let reloaded = try #require(OrbitPainter.texture(index: 1, angle: 0, pixels: 36, cache: cache))
        #expect(reloaded !== neutral && reloaded.width == neutral.width && reloaded.height == neutral.height)
        let original = try #require(neutral.dataProvider?.data) as Data
        let rebuilt = try #require(reloaded.dataProvider?.data) as Data
        #expect(original == rebuilt)
        #expect(OrbitPainter.texture(index: 1, angle: 0, pixels: 33, cache: cache) === reloaded)

        #expect(OrbitPainter.texture(index: 1, angle: 4, pixels: 33) == nil)
        #expect(OrbitPainter.texture(index: -1, angle: 0, pixels: 33) == nil)
        #expect(OrbitPainter.texture(index: 1, angle: 0, pixels: 97)?.width == 176)
        #expect(OrbitPainter.texture(index: 1, angle: 2, pixels: 310)?.width == 320)
        #expect(OrbitPainter.texture(index: 1, angle: 0, pixels: 390)?.width == 400)
    }

    @Test @MainActor func orbitGraphCoversExtendedRingWithoutChangingCoreRadius() {
        let point = OrbitScene.Projection(center: .zero, z: 0, radius: 19.5)
        let bounds = OrbitSurface.spriteBounds(point, center: true)
        for width in [900.0, 1200.0] {
            let image = NSImage(size: CGSize(width: width, height: 600))
            let rect = OrbitPainter.centerRect(radius: point.radius, image: image)
            #expect(rect.midX == 0 && rect.midY == 0)
            #expect(rect.width == (width == 900 ? 117 : 156))
            #expect(rect.height == 78)
            for angle in stride(from: 0.0, to: Double.pi, by: 0.1) {
                #expect(bounds.contains(rect.applying(CGAffineTransform(rotationAngle: angle))))
            }
        }
    }

    @Test @MainActor func orbitGraphClipsLinksAtOverlappingUnrelatedNodesAndBothEndpoints() throws {
        let branches = ["end", "near", "far"].map { id in
            GraphLayout.Branch(id: id, parentID: id == "end" ? "root" : "missing", isHistorical: false)
        }
        let scene = OrbitScene(layout: GraphLayout(rootID: "root", branches: branches), branches: branches)
        let positions = ["root": 10.0, "end": 190, "near": 95, "far": 80]
        let points = scene.bodies.map { body in
            OrbitScene.Projection(center: .init(positions[body.id] ?? 0, 20), z: 0, radius: 10)
        }
        let context = try #require(CGContext(data: nil, width: 200, height: 40, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for focus in [nil, scene.indices["end"]] {
            context.clear(CGRect(x: 0, y: 0, width: 200, height: 40))
            OrbitPainter.links(context, scene: scene, points: points, focus: focus)
            let image = try #require(context.makeImage())
            let bitmap = NSBitmapImageRep(cgImage: image)
            for x in [10, 18, 75, 86, 101, 186, 190] {
                let color = try #require(bitmap.colorAt(x: x, y: 20))
                #expect(color.alphaComponent == 0)
            }
            for x in [30, 62, 115, 170] {
                let color = try #require(bitmap.colorAt(x: x, y: 20))
                #expect(color.alphaComponent > 0)
            }
        }
    }
}

extension NativeSessionTests {
    @Test @MainActor func orbitGraphPredictsAtMostOnePoseOnlyForLargeTurningScenes() {
        var camera = OrbitCamera()
        #expect(OrbitSurface.upcomingAngle(camera, from: -0.09, count: 100) == nil)
        camera.yaw = 0.09
        #expect(OrbitSurface.upcomingAngle(camera, from: 0, count: 30) == nil)
        #expect(OrbitSurface.upcomingAngle(camera, from: 0.09, count: 100) == nil)
        #expect(OrbitSurface.upcomingAngle(camera, from: -1, count: 100) == nil)
        #expect(OrbitSurface.upcomingAngle(camera, from: 0.089, count: 100) == nil)
        #expect(OrbitSurface.upcomingAngle(camera, from: 0, count: 100) == 1)
        camera.yaw = -0.09
        #expect(OrbitSurface.upcomingAngle(camera, from: 0, count: 100) == -1)
        camera.yaw = 1.49
        #expect(OrbitSurface.upcomingAngle(camera, from: 1.41, count: 100) == nil)
    }
}

extension NativeSessionTests {
    @Test @MainActor func orbitGraphRefinesDeferredPosesAtRestAndCancelsSupersededWork() async throws {
        let frame = OrbitPainter.Refinement()
        #expect(!frame.deferIfNeeded(index: 1, angle: 1))
        #expect(!frame.deferIfNeeded(index: 2, angle: 1))
        #expect(frame.deferIfNeeded(index: 63, angle: -3))
        #expect(frame.pending.count == 1)
        let pose = try #require(frame.pending.first)
        #expect(pose.index == 63 && pose.angle == -3)
        let large = try #require(OrbitPainter.texture(index: 64, angle: 2, pixels: 200, refinement: frame))
        #expect(large.width == 256 && frame.pending.count == 1)
        try await frame.prepare()
        let ready = try #require(OrbitPainter.texture(index: 63, angle: -3, pixels: 104, refinement: frame))
        #expect(ready.width == 176 && frame.pending.count == 1)
        let old = Task { try await frame.prepare() }
        old.cancel()
        await #expect(throws: CancellationError.self) { try await old.value }
    }
}

extension NativeSessionTests {
    @Test @MainActor func orbitGraphFinishesVisibleDetailAndCancelsWhenInterrupted() async throws {
        final class FixtureWindow: NSWindow {
            override var isKeyWindow: Bool { true }
            override var occlusionState: NSWindow.OcclusionState { .visible }
        }
        _ = NSApplication.shared
        var snapshot = AgentFixture.snapshot()
        for i in 1...35 {
            let name = "render-\(i)"
            snapshot.agents.append(NativeAgent(target: AgentFixture.target(name), name: name, role: "reviewer",
                                               provider: "codex", state: "idle", parentID: "main"))
        }
        let model = GraphModel(try PortfolioSnapshot(native: snapshot, home: AgentFixture.home))
        let scene = OrbitFilters().scene(model)
        let rect = CGRect(x: 0, y: 0, width: 1080, height: 720)
        let window = FixtureWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let surface = OrbitSurface(frame: rect)
        window.contentView = surface
        surface.update(model: model, scene: scene, paused: false, reduced: true, focus: nil, resetSequence: 0)
        let bitmap = try #require(CGContext(data: nil, width: 2160, height: 1440, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.scaleBy(x: 2, y: 2)
        func draw() {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: true)
            surface.draw(rect)
        }
        func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "",
                charactersIgnoringModifiers: "", isARepeat: false, keyCode: code) else {
                Issue.record("Could not construct a keyboard event for the offscreen graph")
                return
            }
            surface.keyDown(with: event)
        }
        draw()
        key(124, .option)
        draw()
        #expect(surface.refinement == nil && surface.camera.angle == 0)
        key(15)
        draw()
        for _ in 0..<6 { key(24) }
        draw()
        let first = try #require(surface.refinement)
        key(27)
        draw()
        #expect(first.isCancelled)
        key(24)
        draw()
        let visible = try #require(surface.refinement)
        let index = try #require(surface.points.indices.dropFirst().first { rect.contains(surface.points[$0].center.cg) })
        let point = surface.points[index].center
        #expect(surface.hit(point) == index)
        let move = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: surface.convert(point.cg, to: nil),
            modifierFlags: [], timestamp: 1, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 0, pressure: 0))
        surface.mouseMoved(with: move)
        #expect(surface.link == nil && !visible.isCancelled)
        await visible.value
        #expect(surface.hit(point) == index)
        draw()
        #expect(surface.refinement == nil && surface.link == nil)
        for _ in 0..<3 { key(124, .option) }
        draw()
        let interrupted = try #require(surface.refinement)
        surface.stop()
        #expect(interrupted.isCancelled && surface.refinement == nil)
        for _ in 0..<4 { key(124, .option) }
        draw()
        let closing = try #require(surface.refinement)
        window.contentView = nil
        await closing.value
        #expect(closing.isCancelled && surface.refinement == nil && surface.link == nil)
    }
}

@Test func orbitSceneSeparatesDenseSubtreesThroughoutTheirRelativeRotation() {
    // Four differently shaped branches, then groups of seven under a
    // direct report. This reproduces the 100-worker offscreen workspace.
    let initial = [0, 0, 0, 0, 1, 1, 4, 5, 2, 2, 3, 11]
    for count in [30, 100] {
        let branches = (1...count).map { i -> GraphLayout.Branch in
            let parent: Int
            if i <= initial.count {
                parent = initial[i - 1]
            } else {
                let slot = (i - 13) % 7
                let first = i - slot
                parent = [0, first, first, first + 1, first + 2, first + 1, first][slot]
            }
            return .init(id: String(i), parentID: String(parent), isHistorical: false)
        }
        let exact = OrbitScene(layout: GraphLayout(rootID: "0", branches: branches), branches: branches)
        if count == 100 {
            #expect(exact.bodies[74].id == "73" && exact.bodies[81].id == "80")
        }
        for scene in [exact, orbitScene(count), orbitScene(count, flat: true)] {
            let size = CGSize(width: 1366, height: 539)
            var clearance = Double.infinity, misses = 0
            for second in stride(from: 0, through: 700, by: 5) {
                let points = scene.project(at: Double(second), camera: OrbitCamera(), size: size)
                for i in points.indices.dropFirst() {
                    let p = points[i]
                    for q in points[..<i] {
                        clearance = min(clearance, length(p.center - q.center) - 1.26 * (p.radius + q.radius))
                    }
                    guard let parent = scene.bodies[i].parent else { continue }
                    let offset = normalize(points[parent].center - p.center) * (p.radius * 0.65)
                    if OrbitScene.hit(p.center + offset, in: points) != i { misses += 1 }
                }
            }
            #expect(clearance > 0)
            #expect(misses == 0)
        }
    }
}

@Test func orbitSceneReservesSpaceForBranchesAmongDirectReports() {
    // Two small sibling groups, two chains that can swing back across
    // their own ancestors, then a graph with 50 parent-child pairs.
    for count in [10, 20, 30, 46, 100] {
        let branches = (1...count).map { i -> GraphLayout.Branch in
            let parent: Int
            if count == 100 {
                parent = i.isMultiple(of: 2) ? i - 1 : 0
            } else if i <= count - 4 {
                parent = 0
            } else if count == 20 || count == 30 {
                parent = i == count - 3 ? 3 : i == count - 1 ? 4 : i - 1
            } else {
                parent = i <= count - 2 ? 3 : 4
            }
            return .init(id: String(i), parentID: String(parent), isHistorical: false)
        }
        let scene = OrbitScene(layout: GraphLayout(rootID: "0", branches: branches), branches: branches)
        #expect(scene.bodies.count == count + 1)
        for branch in branches {
            let parent = scene.indices[branch.id].flatMap { scene.bodies[$0].parent }
            #expect(parent.map { scene.bodies[$0].id } == branch.parentID)
        }
        let size = CGSize(width: 960, height: 380)
        var clearance = Double.infinity, misses = 0
        for second in stride(from: 0, through: 700, by: 20) {
            let points = scene.project(at: Double(second), camera: OrbitCamera(), size: size)
            for i in points.indices.dropFirst() {
                let point = points[i]
                var nearest = points[0].center - point.center
                for j in points.indices where i != j {
                    let offset = points[j].center - point.center
                    clearance = min(clearance, length(offset) - point.radius - points[j].radius)
                    if length_squared(offset) < length_squared(nearest) { nearest = offset }
                }
                let inside = point.center + normalize(nearest) * (0.65 * point.radius)
                if OrbitScene.hit(inside, in: points) != i { misses += 1 }
            }
        }
        #expect(clearance > 0)
        #expect(misses == 0)
    }
}
