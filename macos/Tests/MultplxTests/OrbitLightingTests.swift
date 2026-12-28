import AppKit
import Testing
@testable import Multplx

private func lightFixture(_ state: String = "busy", turn: String? = "turn", prompt: String? = nil,
                          readOnly: Bool = false, change: (inout NativeAgent) -> Void = { _ in }) throws -> GraphModel {
    var native = AgentFixture.snapshot(readOnly: readOnly)
    let target = AgentFixture.target("leaf", turn: turn)
    native.agents[0] = NativeAgent(target: AgentFixture.target("main", turn: "root"), name: "Main",
                                    role: "orchestrator", provider: "codex", state: "busy")
    native.agents[1] = NativeAgent(target: AgentFixture.target("scope", turn: "scope"), name: "Lead",
                                    role: "coordinator", provider: "codex", state: "busy", parentID: "main")
    native.agents[2] = NativeAgent(target: target, name: "Review", role: "reviewer", provider: "claude",
                                    state: state, parentID: "scope")
    native.agents[3] = NativeAgent(target: AgentFixture.target("other", turn: "other"), name: "Build",
                                    role: "implementer", provider: "cursor", state: "busy", parentID: "main")
    change(&native.agents[2])
    native.questions = prompt.map {
        [NativeQuestion(id: "decision", target: target, kind: $0, text: "Continue?", status: "pending")]
    } ?? []
    return GraphModel(try PortfolioSnapshot(native: native, home: AgentFixture.home))
}

@Test func orbitLightingRequiresCurrentUnblockedChildTurns() throws {
    let leaf = PortfolioTask.key(for: AgentFixture.target("leaf"))
    let active = try lightFixture().nodes.filter(\.workingInOrbit)
    #expect(active.compactMap(\.hostAgent?.id) == ["scope", "leaf", "other"])
    for state in ["starting", "queued", "idle", "blocked", "waiting", "stopping", "interrupted", "failed",
                  "completed", "cancelled", "retired", "uncertain"] {
        let node = try #require(lightFixture(state).byID[leaf])
        #expect(!node.workingInOrbit, "Unexpected light in \(state)")
    }
    let inactive = try [
        lightFixture(turn: nil), lightFixture(turn: ""), lightFixture(prompt: "permission"),
        lightFixture(prompt: "question"), lightFixture(readOnly: true),
        lightFixture { $0.pendingApplicationApproval = true }, lightFixture { $0.paused = true },
        lightFixture { $0.archived = true }, lightFixture { $0.graphHidden = true },
        lightFixture("uncertain") { $0.turnVerification = "awaiting_exit" },
    ]
    for model in inactive {
        #expect(model.byID[leaf]?.workingInOrbit == false)
    }
}

@Test @MainActor func orbitLightingTracksTheSilhouetteFromLeftToRightInBothPalettes() throws {
    let side = 160
    let context = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                         bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    let point = OrbitScene.Projection(center: .init(80, 80), z: 0, radius: 50)
    context.translateBy(x: 0, y: CGFloat(side))
    context.scaleBy(x: 1, y: -1)
    for dark in [true, false] {
        var camera = OrbitCamera()
        camera.roll = .pi / 2
        func pixels(_ time: Double?, index: Int = 13) -> [UInt8] {
            context.clear(CGRect(x: 0, y: 0, width: side, height: side))
            OrbitPainter.sprite(context, point: point, index: index, camera: camera,
                                highlighted: false, question: false, dark: dark, lightTime: time)
            return Array(UnsafeBufferPointer(start: bytes, count: side * side * 4))
        }
        let idle = pixels(nil)
        let period = OrbitPainter.lightPeriod
        #expect(pixels(0) == idle && pixels(period) == idle)
        #expect(pixels(period * 0.5, index: 0) == pixels(nil, index: 0))
        var previous = 0.0
        for phase in [0.35, 0.5, 0.65] {
            let lit = pixels(phase * period)
            var total = 0, moment = 0, changedAlpha = 0, spill = 0
            for i in 0..<(side * side) {
                let offset = i * 4
                let delta = Int(lit[offset]) - Int(idle[offset])
                total += delta
                moment += delta * (i % side)
                if idle[offset + 3] == 0 { spill += abs(delta) }
                if lit[offset + 3] != idle[offset + 3] { changedAlpha += 1 }
            }
            #expect(changedAlpha == 0 && spill == 0)
            #expect(total > 1_000)
            let center = Double(moment) / Double(max(total, 1))
            #expect(center > previous + 6)
            previous = center
        }
        // A rotated launch tower reaches beyond the nominal sprite diameter.
        camera.roll = 0.49
        let tower = pixels(nil, index: 30)
        #expect(pixels(0, index: 30) == tower && pixels(period - 0.0001, index: 30) == tower)
    }
}

extension NativeSessionTests {
    @Test @MainActor func orbitLightingReusesAndStopsTheClockForAFocusedWorker() throws {
        final class FixtureWindow: NSWindow {
            override var backingScaleFactor: CGFloat { 2 }
            override var isKeyWindow: Bool { true }
            override var occlusionState: NSWindow.OcclusionState { .visible }
        }
        _ = NSApplication.shared
        let rect = CGRect(x: 0, y: 0, width: 540, height: 480)
        let window = FixtureWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let surface = OrbitSurface(frame: rect)
        surface.wantsLayer = true
        window.contentView = surface
        defer { surface.stop(); window.close() }
        let model = try lightFixture()
        let id = PortfolioTask.key(for: AgentFixture.target("leaf"))
        let scene = OrbitFilters(scope: id).scene(model)
        try #require(scene.bodies.map(\.id) == [id])
        func update(_ model: GraphModel, live: Bool = true, paused: Bool = false, reduced: Bool = false) {
            surface.update(model: model, scene: scene, paused: paused, reduced: reduced, focus: nil,
                           resetSequence: 0, working: true, live: live)
        }
        func pixels() -> Data? {
            surface.updateLayer()
            guard let object = surface.layer?.contents,
                  CFGetTypeID(object as CFTypeRef) == CGImage.typeID else { return nil }
            let image = object as! CGImage
            return image.dataProvider?.data as Data?
        }
        update(model, live: false)
        let idle = try #require(pixels())
        #expect(surface.link == nil)
        update(model)
        let link = try #require(surface.link)
        for i in 0...24 {
            surface.advance(at: 1 + Double(i) * 0.05)
            update(model)
        }
        #expect(surface.link === link && !surface.turn.working)
        let lit = try #require(pixels())
        #expect(lit != idle)
        // An approval can arrive without changing the graph label or the turn ID.
        update(try lightFixture(prompt: "permission"))
        #expect(surface.link == nil)
        #expect(pixels() == idle)
        update(model)
        #expect(surface.link != nil)
        update(model, reduced: true)
        #expect(surface.link == nil)
        #expect(pixels() == idle)
        update(model, paused: true)
        #expect(surface.link == nil)
        update(model)
        #expect(surface.link != nil)
        update(model, live: false)
        #expect(surface.link == nil)
    }
}
