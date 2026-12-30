import Observation
import SwiftUI
import Testing
import os
@testable import Multplx

/// Keep the event and the replacement snapshot independent. The test drives
/// the gap, so the 16 ms case cannot disappear between two observations.
private actor PresentationPeer: NativeHostTransport {
    private var notify: (@Sendable (NativeHostChange) -> Void)?
    private var held = false
    private var failure: NativeHostError?
    private var cursor: UInt64 = 1
    private var generation: UInt64 = 1
    private var readOnly = false
    private(set) var writes: [String] = []

    func advance(generation: UInt64 = 1, readOnly: Bool = false) {
        self.generation = generation
        self.readOnly = readOnly
        cursor += 1
        held = true
        notify?(.changed(owner: "owner", cursor: cursor))
    }

    func release(failure: NativeHostError? = nil) {
        self.failure = failure
        held = false
    }
    func disconnect() { notify?(.disconnected(.disconnected)) }

    func exchange(_ data: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        struct Request: Decodable { let op: String }
        struct Frame: Encodable {
            let v = 1
            let type = "snapshot"
            let id: String
            let snapshot: NativeHostSnapshot
        }
        let op = try JSONDecoder().decode(Request.self, from: data).op
        guard op == "hello" || op == "snapshot" else {
            writes.append(op)
            throw NativeHostError.invalidFrame
        }
        notify = observe
        let deadline = ContinuousClock.now + .seconds(5)
        while held, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        guard !held else { throw NativeHostError.timedOut }
        if let failure { self.failure = nil; throw failure }
        let fixture = AgentFixture.snapshot(generation: generation)
        var next = NativeHostSnapshot(ownerID: fixture.ownerID, homeID: fixture.homeID, cursor: cursor,
                                      service: "foreground", readOnly: readOnly, observedAtMs: cursor)
        next.agents = fixture.agents
        next.projects = fixture.projects
        next.agents[0].messages = [NativeMessage(id: "reply", role: "assistant", text: "Update \(cursor)", status: "streaming")]
        return try JSONEncoder().encode(Frame(id: id, snapshot: next))
    }
}

// Hold the stream consumer off the main actor while the host publishes
// a failed snapshot and an immediate same-target recovery.
@available(macOS 15, *)
private final class DelayedConsumer: TaskExecutor {
    let queue = DispatchQueue(label: "DelayedConsumer")
    let waiting = OSAllocatedUnfairLock(initialState: false)

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        waiting.withLock { $0 = true }
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

@Suite(.serialized) @MainActor
struct HostPresentationTests {
    @Test func hoverChangesOnlyAnEnabledUnselectedControl() {
        for increased in [false, true] {
            for enabled in [false, true] {
                for selected in [false, true] {
                    for hovered in [false, true] {
                        let opacity = AstraControlAppearance.hoverOpacity(
                            enabled: enabled, selected: selected, hovered: hovered, increasedContrast: increased)
                        if enabled && hovered && !selected {
                            #expect(opacity >= (increased ? 0.9 : 0.8) && opacity < 1)
                        } else { #expect(opacity == 1) }
                    }
                }
            }
        }
    }

    @Test func allSevenPhasesKeepDomainRestrictionsDuringSync() async throws {
        let peer = PresentationPeer()
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        #expect(host.controlState() == .disconnected)
        await host.refresh()
        #expect(host.controlState() == .ready)
        await peer.advance(readOnly: true)
        try await waitForSettings { !host.isReady }
        #expect(host.controlState() == .synchronizing)
        #expect(host.controlState(busy: true) == .busy)
        #expect(host.controlState(pending: true) == .pending)
        #expect(host.controlState(available: false) == .unavailable)
        #expect(host.controlState(readOnly: true) == .readOnly)
        for state in [HostControlState.unavailable, .readOnly, .busy, .pending, .disconnected] {
            #expect(!state.isEnabled)
            #expect(AstraControlAppearance.opacity(enabled: state.isEnabled) == 0.45)
        }
        await peer.release()
        await host.refresh()
        #expect(host.controlState() == .readOnly)
        #expect(!host.hasLiveSnapshot && !host.isReady)
        #expect(await host.readySnapshot(for: AgentFixture.target("main")) == nil)
        await peer.disconnect()
        try await waitForSettings { host.controlState() == .disconnected }
        #expect(await peer.writes.isEmpty)
    }

    @Test func repeatedCursorGapsKeepLivenessAndRenderedButtonsSteady() async throws {
        let peer = PresentationPeer()
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        let portfolio = PortfolioStore(host: host)
        await host.refresh()
        let target = try #require(host.snapshot?.main?.target)
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = host.hasLiveSnapshot
            _ = portfolio.hasLiveProjection
        } onChange: {
            changed.withLock { $0 = true }
        }
        let light = try pixels(host, .light)
        let dark = try pixels(host, .dark)
        #expect(light != dark)
        for delay in [16, 40, 100, 250, 500] {
            let cursor = try #require(host.snapshot?.cursor)
            await peer.advance()
            try await waitForSettings { !host.isReady }
            let state = host.controlState()
            try #require(state == .synchronizing)
            #expect(AstraControlAppearance.opacity(enabled: state.isEnabled) == 1)
            #expect(portfolio.isStale && portfolio.hasLiveProjection)
            do {
                let _: NativeReceipt = try await host.request("stop", NativeTargetPayload(target: target))
                Issue.record("A stale command reached the transport")
            } catch let error as NativeHostError {
                #expect(error == .stale)
            }
            let review = Task { await host.readySnapshot(for: target) }
            try await Task.sleep(for: .milliseconds(delay))
            #expect(!host.isReady && host.hasLiveSnapshot)
            #expect(try pixels(host, .light) == light)
            #expect(try pixels(host, .dark) == dark)
            await peer.release()
            let resolved = await review.value
            #expect(resolved?.cursor == cursor + 1)
            #expect(host.controlState() == .ready)
            #expect(try pixels(host, .light) == light)
            #expect(try pixels(host, .dark) == dark)
        }
        #expect(!changed.withLock { $0 })
        #expect(await peer.writes.isEmpty)
        host.finishSession()
        #expect(changed.withLock { $0 })
        #expect(!host.hasLiveSnapshot)
        #expect(try pixels(host, .light) != light)
        #expect(try pixels(host, .dark) != dark)
    }

    @available(macOS 15, *)
    @Test(arguments: [false, true])
    func readinessRemembersFailedProjectionAcrossFastRecovery(fail: Bool) async throws {
        let peer = PresentationPeer()
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        await host.refresh()
        let target = try #require(host.snapshot?.main?.target)
        await peer.advance()
        try await waitForSettings { host.hasLiveSnapshot && !host.isReady }
        let consumer = DelayedConsumer()
        consumer.queue.suspend()
        let review = Task {
            await withTaskExecutorPreference(consumer) { await host.readySnapshot(for: target) }
        }
        do {
            defer { consumer.queue.resume() }
            try await waitForSettings { consumer.waiting.withLock { $0 } }
            await peer.release(failure: fail ? .timedOut : nil)
            if fail {
                try await waitForSettings { host.problem == .timedOut }
                await peer.advance()
                await peer.release()
            }
            try await waitForSettings { host.isReady }
            #expect(host.snapshot?.main?.target == target)
        }
        let result = await review.value
        #expect(result?.cursor == (fail ? nil : 2))
        #expect(await host.readySnapshot(for: target) != nil)
        #expect(await peer.writes.isEmpty)
    }

    @Test func aSlowReadCannotKeepAnOldClickAlive() async throws {
        let peer = PresentationPeer()
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        await host.refresh()
        await peer.advance()
        try await waitForSettings { !host.isReady }
        let response = await host.readySnapshot(for: AgentFixture.target("main"))
        #expect(response == nil)
        #expect(host.hasLiveSnapshot && !host.isReady)
        await peer.release()
        try await waitForSettings { host.isReady }
        #expect(await peer.writes.isEmpty)
    }

    @Test func catchUpRejectsReplacedTargetsAndCancelledClicks() async throws {
        let peer = PresentationPeer()
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        await host.refresh()
        let reviewed = AgentFixture.target("leaf")
        await peer.advance(generation: 2)
        try await waitForSettings { !host.isReady }
        let changed = Task { await host.readySnapshot(for: reviewed) }
        let cancelled = Task { await host.readySnapshot(for: AgentFixture.target("main")) }
        cancelled.cancel()
        await peer.release()
        #expect(await cancelled.value == nil)
        #expect(await changed.value == nil)
        try await waitForSettings { host.isReady }
        #expect(await host.readySnapshot(for: reviewed) == nil)
        #expect(await host.readySnapshot(for: AgentFixture.target("leaf", generation: 2)) != nil)
        #expect(await peer.writes.isEmpty)
    }

    private struct Frame: Equatable {
        let width, height: Int
        let pixels: Data
    }

    private func pixels(_ host: NativeHostStore, _ mode: ColorScheme) throws -> Frame {
        let controls = HStack(spacing: 10) {
            Button("Save") {}.buttonStyle(AstraButtonStyle(primary: true))
            Button("Review") {}.buttonStyle(AstraButtonStyle())
            AstraIconButton("Refresh", icon: "refresh") {}
        }
        .disabled(!host.hasLiveSnapshot)
        .padding(10)
        .background(AstraStyle.base)
        .environment(\.colorScheme, mode)
        // ImageRenderer.cgImage uses an extended-range intermediate. Even with
        // constant controls its edge pixels can round differently across draws.
        // Render straight to the comparison format and compare every byte.
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var frame: Frame?
        ImageRenderer(content: controls).render { size, draw in
            let width = Int(ceil(size.width))
            let height = Int(ceil(size.height))
            guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                         bytesPerRow: width * 4, space: colorSpace,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let data = bitmap.data else { return }
            draw(bitmap)
            frame = Frame(width: width, height: height, pixels: Data(bytes: data, count: width * height * 4))
        }
        return try #require(frame)
    }
}
