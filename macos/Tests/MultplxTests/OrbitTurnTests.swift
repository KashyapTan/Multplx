import AppKit
import Metal
import Testing
import SwiftUI

@testable import Multplx

@Test func orbitTurnEasesWithoutResettingItsIdleOrReducedPose() {
    var turn = OrbitTurn()
    let idle = turn.pose(radius: 20, scale: 2)
    #expect(!turn.animating && idle.radius == 40)
    turn.update(working: true, reduced: false)
    turn.advance(1)
    #expect(turn.pose(radius: 20, scale: 2) == idle)
    turn.advance(1.1)
    let first = turn.pose(radius: 20, scale: 2)
    #expect(turn.progress > 0 && turn.progress < 1)
    #expect(first.seconds > idle.seconds && first.seconds - idle.seconds < 0.01)
    turn.pause()
    turn.advance(10_000)
    #expect(turn.pose(radius: 20, scale: 2) == first)
    for i in 1...16 { turn.advance(10_000.0 + 0.1 * Double(i)) }
    let active = turn.pose(radius: 500, scale: 3)
    #expect(active.radius == 192 && turn.progress == 1 && active.seconds > first.seconds)
    turn.update(working: false, reduced: false)
    turn.advance(10_001.7)
    #expect(turn.animating && turn.progress < 1)
    turn.update(working: true, reduced: false)
    let reverse = turn.progress
    turn.advance(10_001.8)
    #expect(turn.progress > reverse)
    let still = turn.pose(radius: 4, scale: 1)
    turn.update(working: true, reduced: true)
    #expect(!turn.animating && still.radius == 32)
    turn.advance(20_000)
    #expect(turn.pose(radius: 4, scale: 1) == still)
    turn.update(working: false, reduced: true)
    #expect(!turn.animating && turn.pose(radius: 4, scale: 1) == still)
    turn.update(working: true, reduced: false)
    turn.advance(30_000)
    turn.advance(30_000.1)
    turn.update(working: false, reduced: false)
    for i in 2...6 { turn.advance(30_000.0 + 0.1 * Double(i)) }
    #expect(!turn.animating && turn.progress == 0)
    let settled = turn.pose(radius: 20, scale: 2)
    turn.advance(40_000)
    #expect(turn.pose(radius: 20, scale: 2) == settled)
    #expect(settled.seconds > still.seconds)
}

@Test func orbitTurnKeepsContinuousPhaseAcrossLongTurnsAndInterruptions() {
    var turn = OrbitTurn()
    turn.update(working: true, reduced: false)
    var seconds = turn.pose(radius: 20, scale: 2).seconds
    var distance = 0.0
    var largestStep = 0.0
    var smallestStep = 0.0
    // Six minutes of uninterrupted travel, then reverse the acceleration
    // rapidly at arbitrary inclinations and come to a complete stop.
    let end = 6 * 60 * 60
    for i in 0...(end + 360) {
        if i >= end {
            turn.update(working: i < end + 240 && i % 19 < 8, reduced: false)
        }
        turn.advance(Double(i) / 60)
        let next = turn.pose(radius: 20, scale: 2).seconds
        let step = next - seconds
        smallestStep = min(smallestStep, step)
        largestStep = max(largestStep, step)
        distance += step
        seconds = next
    }
    #expect(smallestStep > -1e-10 && largestStep < 1.0 / 60 + 1e-10)
    #expect(distance > 359 && distance < 366)
    #expect(!turn.animating && turn.progress == 0)
    turn.advance(7200)
    turn.update(working: true, reduced: false)
    turn.advance(7300)
    #expect(seconds == turn.pose(radius: 20, scale: 2).seconds)
}

@Test func orbitTurnMatchesPortfolioTimingAndHoldsAcrossPaletteChanges() {
    // Match the neutral website pose, warm start, cruise and 1.9-second coast.
    var turn = OrbitTurn()
    turn.update(working: true, reduced: false)
    for i in 0...852 {
        if i == 739 { turn.update(working: false, reduced: false) }
        let t = Double(i) / 60
        turn.advance(t)
        func integral(_ x: Double) -> Double { x * x * x * (1 - x / 2) }
        let expected: Double
        if t < 1.45 {
            expected = 1.45 * integral(t / 1.45)
        } else if t <= 12.3 {
            expected = t - 0.725
        } else {
            let x = (t - 12.3) / 1.90
            expected = 11.575 + 1.90 * (x - integral(x))
        }
        let pose = turn.pose(radius: 19.565, scale: 2)
        #expect(abs(pose.seconds - expected) < 1e-10)
    }
    turn.advance(15)
    let dark = turn.pose(radius: 19.565, scale: 2, dark: true)
    let light = turn.pose(radius: 19.565, scale: 2, dark: false)
    #expect(!turn.animating && dark.seconds == light.seconds && dark != light)
    #expect(abs(dark.seconds - 12.525) < 1e-10)
}

@Test @MainActor func orbitWorkerAdvancesBySubpixelStepsWithoutReversing() throws {
    // Reference travel of a first-ring worker on a 2× display.
    let side = 160
    let ctx = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                    bytesPerRow: 4 * side, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.translateBy(x: 0, y: CGFloat(side))
    ctx.scaleBy(x: 2, y: -2)
    let data = try #require(ctx.data)
    let bytes = data.assumingMemoryBound(to: UInt8.self)
    var previous: Double?
    for step in 0...24 {
        ctx.clear(CGRect(x: 0, y: 0, width: 80, height: 80))
        let center = OrbitScene.Point(38 + 0.03 * Double(step), 40.2)
        let point = OrbitScene.Projection(center: center, z: 0, radius: 14.02)
        OrbitPainter.sprite(ctx, point: point, index: 13, camera: OrbitCamera(),
                            highlighted: false, question: false)
        var total = 0, moment = 0
        for pixel in 0..<(side * side) {
            let value = Int(bytes[pixel * 4])
            total += value
            moment += value * (pixel % side)
        }
        #expect(total > 0)
        let centroid = Double(moment) / Double(max(total, 1))
        if let previous { #expect(abs(centroid - previous - 0.06) < 0.04) }
        previous = centroid
    }
}

@Test @MainActor func orbitBackingRasterTracksTheDisplayProfileAtFixedDimensions() throws {
    let bounds = CGRect(x: 0, y: 0, width: 64, height: 64)
    let tile = try #require(OrbitSurface.Raster(bounds: bounds, coverage: bounds, scale: 2))
    let standard = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let wide = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let first = try #require(tile.bitmap(reusing: nil, colorSpace: standard))
    #expect(first.makeImage()?.colorSpace == standard)
    first.fill(bounds)
    let reused = try #require(tile.bitmap(reusing: first, colorSpace: standard))
    #expect(reused === first)
    let contents = try #require(reused.data)
    #expect(UnsafeRawBufferPointer(start: contents, count: reused.height * reused.bytesPerRow).allSatisfy { $0 == 0 })

    let moved = try #require(tile.bitmap(reusing: reused, colorSpace: wide))
    #expect(moved !== reused)
    #expect(moved.makeImage()?.colorSpace == wide)
    let fallback = try #require(tile.bitmap(reusing: moved, colorSpace: CGColorSpaceCreateDeviceGray()))
    #expect(fallback !== moved)
    #expect(fallback.colorSpace == CGColorSpaceCreateDeviceRGB())
    #expect(tile.bitmap(reusing: fallback) === fallback)
}

@Test @MainActor func orbitBackingRasterPreservesFractionalMotionAtBothDisplayScales() throws {
    let bounds = CGRect(x: 0, y: 0, width: 961, height: 559)
    let coverage = CGRect(x: 438.2, y: 241.7, width: 73.1, height: 86.4)
    #expect(OrbitSurface.Raster(bounds: bounds, coverage: .null, scale: 2) == nil)
    var reusable: CGContext?
    for scale: CGFloat in [1, 2, 1] {
        let tile = try #require(OrbitSurface.Raster(bounds: bounds, coverage: coverage, scale: scale))
        #expect(tile.rect.contains(coverage))
        #expect(tile.rect.midX == bounds.midX && tile.rect.midY == bounds.midY)
        #expect(tile.width < 200 * Int(scale) && tile.height < 200 * Int(scale))
        #expect((Int(bounds.width * scale) - tile.width).isMultiple(of: 2))
        #expect((Int(bounds.height * scale) - tile.height).isMultiple(of: 2))
        var prior: Data?
        for i in 0...15 {
            let context = try #require(tile.bitmap(reusing: reusable))
            reusable = context
            #expect(context.width == tile.width && context.height == tile.height)
            let pointer = try #require(context.data)
            let count = context.height * context.bytesPerRow
            let empty = UnsafeRawBufferPointer(start: pointer, count: count)
            #expect(empty.allSatisfy { $0 == 0 })
            context.saveGState()
            tile.project(context)
            #expect(context.ctm.a == scale && context.ctm.d == -scale)
            let center = OrbitScene.Point(bounds.midX + 0.025 * Double(i), bounds.midY + 0.17)
            let worker = OrbitScene.Projection(center: center, z: 0, radius: 14.02)
            OrbitPainter.sprite(context, point: worker, index: 13, camera: OrbitCamera(),
                                highlighted: false, question: false)
            context.restoreGState()
            let bytes = Data(bytes: pointer, count: count)
            #expect(bytes != prior)
            prior = bytes
        }
    }
}

@Test @MainActor func orbitLinkOpacityIsConsistentAcrossGenerationsAndPreservesInspection() throws {
    let branches = ["group", "leaf"].enumerated().map { i, id in
        GraphLayout.Branch(id: id, parentID: i == 0 ? "root" : "group", isHistorical: false)
    }
    let layout = GraphLayout(rootID: "root", branches: branches)
    let scene = OrbitScene(layout: layout, branches: branches)
    let points = scene.bodies.indices.map { i in
        OrbitScene.Projection(center: .init(10 + Double(i) * 90, 20), z: 0, radius: 10)
    }
    let c = try #require(CGContext(data: nil, width: 400, height: 80, bitsPerComponent: 8,
                                  bytesPerRow: 1600, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    c.scaleBy(x: 2, y: 2)
    let bytes = try #require(c.data).assumingMemoryBound(to: UInt8.self)
    for dark in [true, false] {
        func opacity(focus: Int? = nil, contrast: Bool = false) -> [Double] {
            c.clear(CGRect(x: 0, y: 0, width: 200, height: 40))
            OrbitPainter.links(c, scene: scene, points: points, focus: focus, dark: dark, increasedContrast: contrast)
            return [80, 260].map { x in
                // Sum coverage across the 1.52px stroke.
                let alpha = (37...42).reduce(0) { $0 + Int(bytes[1600 * $1 + x * 4 + 3]) }
                return Double(alpha) / (255 * 1.52)
            }
        }
        let normal = opacity()
        #expect(normal.allSatisfy { abs($0 - 0.155) < 0.015 })
        #expect(opacity(focus: scene.indices["leaf"]).allSatisfy { $0 > 0.65 })
        #expect(opacity(contrast: true).allSatisfy { $0 > 0.45 })
    }
}

@Test @MainActor func orbitAvatarsKeepContrastAcrossAppearances() throws {
    func sample(_ id: Int, scheme: ColorScheme) throws -> (ink: Int, mean: Double, wings: Int) {
        let view = OrbitAvatar(index: id, size: 26).environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        #expect(image.width == 52 && image.height == 52)
        let ctx = try #require(CGContext(data: nil, width: 52, height: 52, bitsPerComponent: 8,
                                        bytesPerRow: 208, space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 52, height: 52))
        let data = try #require(ctx.data)
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        var ink = 0, total = 0, opaque = 0, wings = 0
        for offset in stride(from: 0, to: 52 * 208, by: 4) {
            // The projected shadow is 6.5px in radius. Count contrast
            // outside it, including the translucent dust on both sides.
            if abs(offset / 4 % 52 - 26) > 8 {
                let gray = Int(bytes[offset])
                wings += scheme == .light ? Int(bytes[offset + 3]) - gray : gray
            }
            if bytes[offset + 3] > 150 && bytes[offset] < 140 { ink += 1 }
            if bytes[offset + 3] > 235 {
                total += Int(bytes[offset])
                opaque += 1
            }
        }
        return (ink, Double(total) / Double(max(opaque, 1)), wings)
    }
    let lightCenter = try sample(0, scheme: .light)
    let darkCenter = try sample(0, scheme: .dark)
    #expect(lightCenter.ink > 95 && lightCenter.mean < 80)
    #expect(lightCenter.wings > 8 * 255 && darkCenter.wings > 8 * 255)
    let lightWorker = try sample(26, scheme: .light)
    let darkWorker = try sample(26, scheme: .dark)
    #expect(lightWorker.mean > darkWorker.mean + 20)
    #expect(lightWorker.ink > 10)
}

extension NativeSessionTests {
    @Test @MainActor func orbitTurnUsesTheSameRestingAssetBeforeAndAfterMetalStarts() async throws {
        func pixels(_ image: CGImage) throws -> [UInt8] {
            let canvas = try #require(CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8,
                                               bytesPerRow: 1280, space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            canvas.draw(image, in: CGRect(x: 0, y: 0, width: 320, height: 200))
            let buffer = try #require(canvas.data)
            return Array(UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: 256_000))
        }
        var darkPixels: [UInt8]?
        for dark in [true, false] {
            let idle = try #require(OrbitCatalog.restingTurn(dark: dark))
            #expect(idle.pose == OrbitTurn().pose(radius: 19.5, scale: 2, dark: dark))
            #expect(idle.image.width == 320 && idle.image.height == 200)
            let reference = try pixels(idle.image)
            if dark { darkPixels = reference }
            else {
                let opposite = try #require(darkPixels)
                let difference = zip(opposite, reference).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
                #expect(difference > 100_000)
            }
            let fresh = await OrbitAccretion.shared.frame(radius: idle.pose.radius, seconds: 0, dark: dark)
            guard MTLCreateSystemDefaultDevice() != nil else {
                #expect(fresh == nil)
                continue
            }
            let rendered = try #require(fresh)
            let actual = try pixels(rendered)
            // Allow rounding differences among GPU families and color profiles.
            let delta = zip(reference, actual).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            #expect(Double(delta) / Double(actual.count) < 1)
        }
    }

    @Test @MainActor func orbitTurnDrivesEvenALoneOrchestratorAndStopsWhenCovered() throws {
        final class FixtureWindow: NSWindow {
            // Begin at the packaged sprite's scale. An idle resize would need
            // a MainActor callback between these synchronous clock advances.
            override var backingScaleFactor: CGFloat { 2 }
            override var isKeyWindow: Bool { true }
            override var occlusionState: NSWindow.OcclusionState { .visible }
        }
        _ = NSApplication.shared
        let rect = CGRect(x: 0, y: 0, width: 960, height: 558)
        let window = FixtureWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let surface = OrbitSurface(frame: rect)
        surface.wantsLayer = true
        window.contentView = surface
        defer { surface.stop(); window.close() }
        let model = GraphModel(try AgentFixture.portfolio())
        let layout = GraphLayout(rootID: GraphModel.rootID, branches: [])
        let scene = OrbitScene(layout: layout, branches: [])
        func update(_ working: Bool, covered: Bool = false, reduced: Bool = false) {
            surface.update(model: model, scene: scene, paused: covered, reduced: reduced,
                           focus: nil, resetSequence: 0, working: working)
        }
        update(false)
        let idle = try #require(OrbitCatalog.restingTurn(dark: true))
        let radius = try #require(surface.points.first?.radius)
        #expect(surface.turn.pose(radius: radius, scale: window.backingScaleFactor) == idle.pose)
        #expect(!surface.wantsMotion && surface.link == nil)
        update(true)
        #expect(surface.link != nil)
        surface.advance(at: 1)
        surface.advance(at: 1.1)
        let motion = surface.turn.pose(radius: 20, scale: 2)
        #expect(motion.seconds > idle.pose.seconds)
        update(true, covered: true)
        #expect(surface.link == nil)
        update(true)
        surface.advance(at: 100)
        #expect(surface.turn.pose(radius: 20, scale: 2) == motion)
        update(false)
        for i in 1...6 { surface.advance(at: 100 + Double(i) * 0.1) }
        #expect(surface.link == nil && !surface.turn.animating)
        update(true, reduced: true)
        #expect(surface.link == nil && !surface.turn.animating && surface.turn.working)

        // A worker scene must advance at *every* presentation time,
        // even on a variable refresh display and while Metal is pending.
        let workers = OrbitFilters().scene(model)
        surface.update(model: model, scene: workers, paused: false, reduced: false,
                       focus: nil, resetSequence: 0, working: true)
        #expect(OrbitSurface.preferredRate(conservingPower: false, workersMoving: true) == 60)
        #expect(OrbitSurface.preferredRate(conservingPower: true, workersMoving: true) == 30)
        window.colorSpace = .displayP3
        var time = 200.0
        surface.advance(at: time)
        let start = surface.clock.time
        let layer = try #require(surface.layer)
        #expect(surface.wantsUpdateLayer && layer.contentsGravity == .center)
        #expect(layer.contentsScale == window.backingScaleFactor)
        let first = try #require(layer.contents)
        try #require(CFGetTypeID(first as CFTypeRef) == CGImage.typeID)
        let initialImage = first as! CGImage
        #expect(initialImage.colorSpace == NSColorSpace.displayP3.cgColorSpace)
        // Moving to a different display can change the profile at the same scale.
        window.colorSpace = .sRGB
        for rate in [120.0, 60, 48, 59.94, 30] {
            time += 1 / rate
            surface.advance(at: time)
            #expect(abs(surface.clock.time - start - (time - 200)) < 1e-6)
        }
        let last = try #require(layer.contents)
        #expect(first as AnyObject !== last as AnyObject)
        try #require(CFGetTypeID(last as CFTypeRef) == CGImage.typeID)
        let movedImage = last as! CGImage
        #expect(movedImage.colorSpace == NSColorSpace.sRGB.cgColorSpace)
        let held = surface.clock.time
        let button = try #require((surface.accessibilityChildren() as? [NSAccessibilityElement])?.last)
        button.setAccessibilityFocused(true)
        #expect(surface.link == nil && surface.staticTurn)
        button.setAccessibilityFocused(false)
        #expect(surface.link != nil && !surface.staticTurn)
        surface.advance(at: 500)
        #expect(surface.clock.time == held)
        surface.advance(at: 500 + 1.0 / 60)
        #expect(abs(surface.clock.time - held - 1.0 / 60) < 1e-6)

        // The same pointer that shows the label must hold both the orbit
        // projection and the central particle clock even on long inspections.
        let worker = try #require(surface.points.indices.dropFirst().first)
        let target = surface.convert(surface.points[worker].center.cg, to: nil)
        let move = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: target, modifierFlags: [],
                                                   timestamp: 501, windowNumber: window.windowNumber,
                                                   context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        surface.mouseMoved(with: move)
        #expect(surface.inspectedIndex == worker && surface.link == nil && surface.staticTurn)
        let before = surface.points.map(\.center)
        let phase = surface.turn.pose(radius: 20, scale: 2)
        surface.advance(at: 950)
        #expect(surface.points.map(\.center) == before)
        #expect(surface.turn.pose(radius: 20, scale: 2) == phase)
        surface.mouseExited(with: move)
        surface.advance(at: 980)
        #expect(surface.link != nil && surface.inspectedIndex == nil)
        #expect(surface.points.map(\.center) == before)
        #expect(surface.turn.pose(radius: 20, scale: 2) == phase)
        surface.advance(at: 980 + 1.0 / 60)
        #expect(surface.points.map(\.center) != before)
        surface.update(model: model, scene: workers, paused: false, reduced: true,
                       focus: nil, resetSequence: 0, working: true)
        let reduced = surface.turn.pose(radius: 20, scale: 2)
        surface.advance(at: 1_980)
        #expect(surface.staticTurn && surface.link == nil && surface.turn.pose(radius: 20, scale: 2) == reduced)
    }

    @Test @MainActor func orbitTurnStartsAfterOneXIdleResizeOrPresentsFallback() async throws {
        final class FixtureWindow: NSWindow {
            override var backingScaleFactor: CGFloat { 1 }
            override var isKeyWindow: Bool { true }
            override var occlusionState: NSWindow.OcclusionState { .visible }
        }
        _ = NSApplication.shared
        let rect = CGRect(x: 0, y: 0, width: 960, height: 558)
        let window = FixtureWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let surface = OrbitSurface(frame: rect)
        surface.wantsLayer = true
        window.contentView = surface
        defer { surface.stop(); window.close() }
        let model = GraphModel(try AgentFixture.portfolio())
        let scene = OrbitScene(layout: GraphLayout(rootID: GraphModel.rootID, branches: []), branches: [])
        func update(_ working: Bool) {
            surface.update(model: model, scene: scene, paused: false, reduced: false,
                           focus: nil, resetSequence: 0, working: working)
        }
        // Observe publication, not a presumed GPU latency. The test supplies
        // every presentation timestamp, including those before the resize.
        func waitForFrame(after seconds: Double) async throws {
            func ready() -> Bool { surface.staticTurn || (surface.turnFrame?.pose.seconds ?? -1) > seconds }
            let deadline = ContinuousClock.now + .seconds(10)
            while !ready(), ContinuousClock.now < deadline {
                try Task.checkCancellation()
                await Task.yield()
            }
            try #require(ready())
        }
        update(false)
        surface.updateLayer()
        let layer = try #require(surface.layer)
        #expect(layer.contentsScale == 1 && layer.contents != nil)
        update(true)
        let display = try #require(surface.link)
        display.isPaused = true
        surface.advance(at: 1)
        surface.advance(at: 1.1)
        #expect(surface.turn.progress == 0)
        try await waitForFrame(after: -1)
        if MTLCreateSystemDefaultDevice() == nil {
            surface.updateLayer()
            #expect(surface.staticTurn && surface.turnFrame == nil && surface.link == nil)
            #expect(OrbitCatalog.restingTurn(dark: true) != nil && layer.contents != nil)
        } else {
            let idle = try #require(surface.turnFrame)
            #expect(idle.pose.radius == 32 && idle.pose.seconds == 0)
            #expect(surface.link === display && !surface.staticTurn)
            surface.advance(at: 100)
            #expect(surface.turn.progress == 0)
            surface.advance(at: 100.1)
            try await waitForFrame(after: 0)
            let moving = try #require(surface.turnFrame)
            #expect(moving.pose.radius == 32 && moving.pose.seconds > 0 && moving.pose.seconds < 0.01)
            #expect(moving.image !== idle.image)
        }
    }

    @Test @MainActor func orbitTurnKeepsNamesOnInspectionOnlyAndPreservesPicking() throws {
        _ = NSApplication.shared
        let model = GraphModel(try AgentFixture.portfolio())
        let scene = OrbitFilters().scene(model)
        let surface = OrbitSurface(frame: CGRect(x: 0, y: 0, width: 960, height: 560))
        defer { surface.stop() }
        func update(_ scene: OrbitScene, working: Bool, paused: Bool = false, reduced: Bool = false) {
            surface.update(model: model, scene: scene, paused: paused, reduced: reduced,
                           focus: nil, resetSequence: 0, working: working)
        }
        update(scene, working: false)
        let before = surface.points.map(\.center)
        update(scene, working: true)
        #expect(surface.turn.animating)
        #expect(surface.points.map(\.center) == before)
        #expect(surface.inspectedIndex == nil && !surface.staticTurn)
        let buttons = try #require(surface.accessibilityChildren() as? [NSAccessibilityElement])
        #expect(buttons.first?.accessibilityLabel()?.contains("Working") == true)
        update(scene, working: true, paused: true)
        #expect(surface.link == nil && surface.turn.working)
        update(scene, working: true, reduced: true)
        #expect(surface.link == nil && !surface.turn.animating)
        #expect(surface.inspectedIndex == nil && surface.staticTurn)
        for (i, button) in buttons.enumerated() {
            button.setAccessibilityFocused(true)
            #expect(surface.inspectedIndex == i)
            button.setAccessibilityFocused(false)
            #expect(surface.inspectedIndex == nil)
        }
        for i in before.indices { #expect(surface.hit(before[i]) == i) }
        let scope = PortfolioTask.key(for: AgentFixture.target("scope"))
        update(OrbitFilters(scope: scope).scene(model), working: true)
        #expect(!surface.turn.working && surface.turnFrame == nil)
        #expect(surface.inspectedIndex == nil && !surface.staticTurn)
        update(scene, working: false)
        #expect(surface.inspectedIndex == nil && !surface.staticTurn)
    }
}
