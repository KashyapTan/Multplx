import CryptoKit
import Foundation

/// Hidden agents remain host-owned. Remember only local graph presentation,
/// using opaque digests instead of putting task or conversation IDs in defaults.
struct SessionGraphVisibility {
    private let key: String

    init?(_ snapshot: NativeHostSnapshot?, displaying id: String?) {
        guard let snapshot, let id, snapshot.workspaceSessionID == id else { return nil }
        key = "orbit.session.visibility.v1." + Self.digest(snapshot.orbitDeckScope(home: snapshot.homeID))
    }

    private static func digest(_ value: String) -> String {
        Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
    }

    private func marker(_ id: String) -> String { Self.digest(key + id) }

    func save(_ filters: OrbitFilters, defaults: UserDefaults) {
        if filters.collapsed.isEmpty && !filters.includeHistory {
            defaults.removeObject(forKey: key)
            return
        }
        defaults.set(["history": filters.includeHistory, "branches": filters.collapsed.map(marker).sorted()],
                     forKey: key)
    }

    func restore(agents: [NativeAgent], defaults: UserDefaults) -> OrbitFilters {
        guard let prior = defaults.dictionary(forKey: key),
              let history = prior["history"] as? Bool,
              let branches = prior["branches"] as? [String] else { return OrbitFilters() }
        let markers = Set(branches)
        let collapsed = agents.compactMap { agent -> String? in
            let id = agent.target.taskID == "main" ? GraphModel.rootID : PortfolioTask.key(for: agent.target)
            return markers.contains(marker(id)) ? id : nil
        }
        return OrbitFilters(includeHistory: history, collapsed: Set(collapsed))
    }
}

extension Workspace {
    func saveSessionVisibility(defaults: UserDefaults) {
        guard host.hasLiveSnapshot,
              let visibility = SessionGraphVisibility(host.snapshot, displaying: displayedSessionID) else { return }
        visibility.save(orbitFilters, defaults: defaults)
    }

    func sessionVisibility(defaults: UserDefaults) -> OrbitFilters {
        guard let current = host.snapshot,
              let visibility = SessionGraphVisibility(current, displaying: displayedSessionID) else { return OrbitFilters() }
        return visibility.restore(agents: current.agents, defaults: defaults)
    }
}
