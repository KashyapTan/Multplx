import Darwin
import Foundation

struct PerformanceWidgetSample: Decodable, Sendable, Equatable {
    let owner: String
    let observedAtMs, monotonicNs, cpuNs, footprintBytes: UInt64

    enum CodingKeys: String, CodingKey {
        case owner = "owner_id", observedAtMs = "observed_at_ms", monotonicNs = "monotonic_ns"
        case cpuNs = "cpu_ns", footprintBytes = "footprint_bytes"
    }

    var observed: Date { Date(timeIntervalSince1970: Double(observedAtMs) / 1_000) }

    var valid: Bool {
        !owner.isEmpty && (1...253_402_300_799_999).contains(observedAtMs) && monotonicNs > 0 && footprintBytes > 0
    }

    // The app and runtime read the same CPU counters. Both report
    // nanoseconds even on machines where Mach absolute time uses other units.
    static func application() async -> Self? {
        var usage = rusage_info_v0()
        let result = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V0, $0)
            }
        }
        guard result == 0 else { return nil }
        return Self(owner: "application", observedAtMs: UInt64(Date.now.timeIntervalSince1970 * 1_000),
                    monotonicNs: clock_gettime_nsec_np(CLOCK_MONOTONIC),
                    cpuNs: clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID),
                    footprintBytes: usage.ri_phys_footprint)
    }

    @MainActor static func runtime(_ host: NativeHostStore, owner: String) async throws -> Self? {
        guard host.hasLiveSnapshot, let target = host.snapshot?.main?.target, target.ownerID == owner else { return nil }
        let sample: Self = try await host.request("read_performance", NativeTargetPayload(target: target))
        guard !Task.isCancelled, host.hasLiveSnapshot, host.snapshot?.ownerID == owner,
              sample.owner == owner, sample.valid else { return nil }
        return sample
    }
}

enum PerformanceWidgetMetric: String, CaseIterable {
    case cpu = "CPU"
    case memory = "Memory"

    /// Decimal footprint units match the bytes reported by both processes.
    /// Keep a small nonzero reading distinct from an idle process.
    func format(_ value: Double, compact: Bool = false) -> String {
        let unit: (scale: Double, suffix: String)
        switch self {
        case .cpu: unit = (1, "%")
        case .memory:
            switch value {
            case 1_000_000_000_000...: unit = (1e12, "TB")
            case 1_000_000_000...: unit = (1e9, "GB")
            case 1_000_000...: unit = (1e6, "MB")
            case 1_000...: unit = (1e3, "KB")
            default: unit = (1, "B")
            }
        }
        let scaled = value / unit.scale
        let digits = compact && scaled >= 10 ? 0 : (self == .memory && scaled < 10 && !compact ? 2 : 1)
        let number = scaled > 0 && scaled < 0.1
            ? "<" + 0.1.formatted(.number)
            : scaled.formatted(.number.grouping(.never).precision(.fractionLength(0...digits)))
        return number + (compact || self == .cpu ? "" : " ") + unit.suffix
    }

    var explanation: String {
        self == .cpu ? "CPU time per process. One fully used core is 100%. Several cores can exceed 100%."
                     : "Physical memory footprint per process, in decimal units."
    }
}

struct PerformanceWidgetHistory {
    typealias Sample = PerformanceWidgetSample
    struct Point {
        let sample: Sample
        let cpu: Double?

        func value(_ metric: PerformanceWidgetMetric) -> Double? {
            metric == .cpu ? cpu : Double(sample.footprintBytes)
        }
    }

    static let capacity = 30
    private(set) var points: [Point] = []

    mutating func record(_ sample: Sample?) {
        guard let sample, sample.valid else {
            points.removeAll(keepingCapacity: true)
            return
        }
        var cpu: Double?
        if let prior = points.last?.sample, prior.owner == sample.owner,
           prior.monotonicNs < sample.monotonicNs, prior.cpuNs <= sample.cpuNs,
           sample.monotonicNs - prior.monotonicNs <= 20_000_000_000 {
            cpu = 100 * Double(sample.cpuNs - prior.cpuNs) / Double(sample.monotonicNs - prior.monotonicNs)
        } else {
            points.removeAll(keepingCapacity: true)
        }
        if points.count == Self.capacity { points.removeFirst() }
        points.append(Point(sample: sample, cpu: cpu))
    }

    func reading(_ metric: PerformanceWidgetMetric, compact: Bool = false) -> String {
        guard let point = points.last else { return "—" }
        guard let value = point.value(metric) else { return "…" }
        return metric.format(value, compact: compact)
    }

    func label(_ metric: PerformanceWidgetMetric) -> String {
        guard let point = points.last else { return "Unavailable" }
        guard let value = point.value(metric) else { return "Measuring…" }
        return metric.format(value)
    }
}

/// SwiftUI owns each sampling task. Never overlap requests, queue detached
/// timers or produce catch-up bursts after a slow reply.
enum PerformanceWidgetSampling {
    static func cadence(active: Bool, collapsed: Bool, runtime: Bool) -> Duration? {
        guard active, !(runtime && collapsed) else { return nil }
        return collapsed ? .seconds(10) : .seconds(3)
    }

    @MainActor static func run(interval: Duration?, sample: () async -> Bool) async {
        guard let interval else { return }
        while !Task.isCancelled {
            guard await sample() else { return }
            do { try await Task.sleep(for: interval, tolerance: .milliseconds(300)) }
            catch { return }
        }
    }
}
