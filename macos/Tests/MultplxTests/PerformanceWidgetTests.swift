import SwiftUI
import Testing
@testable import Multplx

@MainActor struct PerformanceWidgetTests {
    private func sample(_ seconds: UInt64, _ cpu: UInt64, owner: String = "app", memory: UInt64 = 12_000_000)
        -> PerformanceWidgetSample {
        PerformanceWidgetSample(owner: owner, observedAtMs: 1_800_000_000_000 + seconds * 1000,
                                monotonicNs: seconds * 1_000_000_000, cpuNs: cpu, footprintBytes: memory)
    }

    @Test func perCoreCPUIsNotClampedAndMemoryIsAnInstantaneousFootprint() {
        var history = PerformanceWidgetHistory()
        #expect(history.label(.cpu) == "Unavailable")
        history.record(sample(1, 0))
        #expect(history.label(.cpu) == "Measuring…")
        #expect(history.label(.memory) == "12 MB")
        history.record(sample(4, 4_500_000_000))
        #expect(history.points.last?.cpu == 150)
        #expect(history.label(.cpu) == "150%")
        history.record(sample(7, 4_500_000_000))
        #expect(history.points.last?.cpu == 0)
        history.record(sample(8, 1))
        #expect(history.points.count == 1)
        history.record(sample(8, 2))
        #expect(history.points.last?.cpu == nil)
        history.record(sample(40, 3))
        #expect(history.points.last?.cpu == nil)
        history.record(sample(41, 4, owner: "new"))
        #expect(history.points.last?.cpu == nil)
        history.record(sample(42, 5, memory: 0))
        #expect(history.points.isEmpty)
    }

    @Test func boundedHistoryAndSeparateProcessTimestamps() throws {
        var app = PerformanceWidgetHistory()
        var runtime = PerformanceWidgetHistory()
        for second in 1...10_000 as ClosedRange<UInt64> {
            app.record(sample(second, second * 500_000_000))
        }
        #expect(app.points.count == 30)
        runtime.record(sample(9_998, 0, owner: "runtime"))
        runtime.record(sample(10_001, 750_000_000, owner: "runtime"))
        let graph = PerformanceWidgetGraph.Plot(app: app, runtime: runtime, metric: .cpu)
        #expect(graph.first == app.points.first?.sample)
        #expect(graph.last == runtime.points.last?.sample)
        let entry = try #require(graph.runtime.first)
        #expect(graph.position(entry, size: CGSize(width: 160, height: 40)) == CGPoint(x: 160, y: 20))
        #expect(graph.description(.cpu).contains("Runtime, 25%"))
        let memory = PerformanceWidgetGraph.Plot(app: app, runtime: runtime, metric: .memory)
        #expect(memory.runtime.count == 2)
        #expect(memory.maximum == 12_000_000)
        app.record(nil)
        let empty = PerformanceWidgetGraph.Plot(app: app, runtime: app, metric: .cpu)
        #expect(empty.first == nil && empty.last == nil)
    }

    @Test func offInactiveCollapsedAndCancellation() async {
        typealias Sampling = PerformanceWidgetSampling
        var calls = 0
        for runtime in [false, true] {
            let interval = Sampling.cadence(active: false, collapsed: false, runtime: runtime)
            #expect(interval == nil)
            await Sampling.run(interval: interval) { calls += 1; return false }
            #expect(Sampling.cadence(active: true, collapsed: false, runtime: runtime) == .seconds(3))
        }
        #expect(calls == 0)
        #expect(Sampling.cadence(active: true, collapsed: true, runtime: true) == nil)
        #expect(Sampling.cadence(active: true, collapsed: true, runtime: false) == .seconds(10))
        let signal = AsyncStream<Void>.makeStream()
        let running = Task {
            await Sampling.run(interval: .seconds(60)) {
                calls += 1
                signal.continuation.yield(())
                return true
            }
        }
        for await _ in signal.stream { break }
        running.cancel()
        await running.value
        #expect(calls == 1)
    }

    @Test func foregroundAndBackgroundOwnersOnlyReceiveScopedReads() async throws {
        for mode in ["foreground", "background", "recovery"] {
            let transport = PerformanceWidgetTransport(service: mode)
            let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                       transport: transport)
            await host.refresh()
            let wrong = try await PerformanceWidgetSample.runtime(host, owner: "other")
            #expect(wrong == nil)
            let sample = try await PerformanceWidgetSample.runtime(host, owner: "host")
            if mode == "recovery" {
                #expect(sample == nil)
                #expect(await transport.operations == ["hello"])
            } else {
                #expect(sample?.footprintBytes == 234_000_000)
                #expect(sample?.owner == "host")
                #expect(await transport.operations == ["hello", "read_performance"])
                await transport.replaceOwner()
                let replaced = try await PerformanceWidgetSample.runtime(host, owner: "host")
                #expect(replaced == nil)
                await transport.reject()
                await #expect(throws: NativeHostError(code: "invalid_request", message: "Unsupported")) {
                    try await PerformanceWidgetSample.runtime(host, owner: "host")
                }
                #expect(host.isReady)
            }
        }
    }

    @Test func processCountersAreAvailableForTheTestProcessItself() async throws {
        let sample = try #require(await PerformanceWidgetSample.application())
        #expect(sample.valid)
        #expect(sample.owner == "application")
        #expect(sample.cpuNs > 0)
    }
}

private actor PerformanceWidgetTransport: NativeHostTransport {
    private let service: String
    private var owner = "host"
    private var unsupported = false
    private(set) var operations: [String] = []

    init(service: String) { self.service = service }
    func replaceOwner() { owner = "new-owner" }
    func reject() { unsupported = true }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let body = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let operation = try #require(body["op"] as? String)
        operations.append(operation)
        if operation == "hello" {
            return Data("""
            {"v":1,"id":"\(id)","type":"snapshot","snapshot":{
              "home_id":"test","owner_id":"host","cursor":1,"service":"\(service)",
              "read_only":\(service == "recovery"),"observed_at_ms":123,
              "agents":[{"name":"Root","provider":"codex","state":"busy","role":"main",
                "target":{"home_id":"test","owner_id":"host","epoch":1,"conversation_id":"main",
                "task_id":"main","attempt_id":"test","generation":1,"revision":1,"execution_id":"run"}}]}}
            """.utf8)
        }
        guard operation == "read_performance", Set(body.keys) == ["id", "v", "op", "target"],
              (body["target"] as? [String: Any])?["owner_id"] as? String == "host" else {
            throw NativeHostError.invalidFrame
        }
        if unsupported {
            return Data("""
            {"v":1,"id":"\(id)","type":"error","code":"invalid_request","message":"Unsupported"}
            """.utf8)
        }
        return Data("""
        {"v":1,"id":"\(id)","type":"performance","owner_id":"\(owner)","observed_at_ms":123,
         "monotonic_ns":20000000,"cpu_ns":14500,"footprint_bytes":234000000}
        """.utf8)
    }
}

extension PerformanceWidgetTests {
    @Test func coveredWidgetsDoNotSampleButEnabledEnlargementCanReadTheRuntime() async throws {
        let fixture = PerformanceWidgetTransport(service: "foreground")
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: fixture)
        await host.refresh()
        let workspace = Workspace(demo: true, host: host)
        let snapshot = try PortfolioSnapshot(native: #require(host.snapshot), home: host.home)
        let size = CGSize(width: 480, height: 320)
        for (enabled, expanded, phase) in [(false, false, ScenePhase.active), (false, true, .active),
                                           (true, true, .inactive), (true, true, .active)] {
            let context = WidgetContext(workspace: workspace, snapshot: snapshot, size: size,
                                        collapsed: false, stale: false, expanded: expanded)
            let renderer = ImageRenderer(content: PerformanceWidget(context: context)
                .disabled(!enabled).environment(\.scenePhase, phase))
            renderer.proposedSize = ProposedViewSize(size)
            _ = try #require(renderer.cgImage)
            defer { withExtendedLifetime(renderer) {} }
            let expectingRead = enabled && phase == .active
            if expectingRead {
                let deadline = ContinuousClock.now + .seconds(1)
                while await fixture.operations.count == 1, .now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
            } else {
                await Task.yield()
            }
            let expected = expectingRead ? ["hello", "read_performance"] : ["hello"]
            #expect(await fixture.operations == expected)
        }
    }

    @Test func layoutsFitCollapsedShortAndExpandedProposals() async throws {
        let fixture = PerformanceWidgetTransport(service: "foreground")
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: fixture)
        await host.refresh()
        let workspace = Workspace(demo: true, host: host)
        let snapshot = try PortfolioSnapshot(native: #require(host.snapshot), home: host.home)
        for size in [CGSize(width: 96, height: 20), CGSize(width: 135, height: 64), CGSize(width: 366, height: 310)] {
            let context = WidgetContext(workspace: workspace, snapshot: snapshot, size: size,
                                        collapsed: size.height == 20, stale: false)
            for content in [AnyView(UsageWidget(context: context)), AnyView(PerformanceWidget(context: context))] {
                let renderer = ImageRenderer(content: content.environment(\.scenePhase, .active))
                renderer.proposedSize = ProposedViewSize(size)
                let image = try #require(renderer.cgImage)
                #expect(image.width <= Int(size.width))
                #expect(image.height <= Int(size.height))
            }
            if context.collapsed { #expect(await fixture.operations == ["hello"]) }
        }
        // An offscreen renderer may start the view task for each expanded
        // view once. No provider, settings or mutation requests are allowed.
        let operations = await fixture.operations
        #expect(operations.count <= 3)
        #expect(operations.dropFirst().allSatisfy { $0 == "read_performance" })
    }
}
