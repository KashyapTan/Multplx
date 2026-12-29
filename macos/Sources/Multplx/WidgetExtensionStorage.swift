import Foundation
import Observation

/// Only the host's compare-and-set refusal on a current storage.write.
struct WidgetStorageConflict: Error {}

/// Per-mount hints. Never substitute a hinted revision for an editor's
/// expected_revision or retain the user's document outside the frame.
@MainActor @Observable final class WidgetExtensionStorage {
    enum Notice: String {
        case updated = "Updated elsewhere"
        case conflict = "Save conflict"
    }

    private(set) var notice: Notice?
    var saves = 0
    @ObservationIgnored private(set) var conflicts: UInt64 = 0
    @ObservationIgnored private var observed: UInt64 = 0
    @ObservationIgnored private var newest: UInt64 = 0
    @ObservationIgnored private var delivered: UInt64 = 0
    @ObservationIgnored private var scheduled = false
    @ObservationIgnored var changed: (@MainActor (UInt64) -> Void)?

    func conflict() {
        conflicts += 1
        notice = .conflict
    }

    private struct Receipt: Decodable { let revision: UInt64 }

    @discardableResult
    func confirm(_ data: Data, since started: UInt64) -> UInt64? {
        guard let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
              receipt.revision <= 9_007_199_254_740_991 else { return nil }
        observed = max(observed, receipt.revision)
        // A read already in flight at the time of a refusal cannot
        // acknowledge the conflict, even if its reply arrived later.
        if notice != nil, observed >= newest, started == conflicts { notice = nil }
        return receipt.revision
    }

    func receive(_ revision: UInt64, in session: WidgetExtensionSession) {
        guard revision > max(newest, observed) else { return }
        newest = revision
        offer(in: session)
    }

    func offer(in session: WidgetExtensionSession) {
        guard newest > observed, session.initialized, session.current else { return }
        if notice == nil { notice = .updated }
        guard changed != nil, !scheduled, newest > delivered else { return }
        scheduled = true
        Task { @MainActor [weak session, weak self] in
            guard let self else { return }
            scheduled = false
            guard session?.current == true, let changed, newest > max(observed, delivered) else { return }
            delivered = newest
            changed(newest)
        }
    }
}
