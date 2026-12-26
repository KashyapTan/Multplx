import CryptoKit
import Foundation

struct ProjectUpdatesHistory {
    struct Group: Identifiable {
        let id, name: String
        let events: [NativeEvent]
        let lastVisit: Date?
        let missingHistory: Bool
        fileprivate let key: String
        fileprivate let seen: Set<String>

        // A host cursor belongs to a whole snapshot, not to an individual
        // event. Save opaque IDs so late arrivals, equal timestamps and
        // untimed records cannot disappear behind a wall-clock cutoff.
        func markVisited(defaults: UserDefaults, now: Date = Date()) {
            guard !missingHistory else { return }
            let visit = Visit(date: now, events: seen)
            guard let data = try? JSONEncoder().encode(visit) else { return }
            defaults.set(data, forKey: key)
        }
    }

    private struct Visit: Codable {
        let date: Date
        let events: Set<String>
    }

    let groups: [Group]
    let unbound: Int
    let incomplete: Bool
    var count: Int { groups.reduce(0) { $0 + $1.events.count } }

    init(state: NativeHostSnapshot, events: [NativeEvent], partial: Bool, defaults: UserDefaults) {
        var buckets = [String: [NativeEvent]]()
        var unmatched = 0
        let agents = Dictionary(grouping: state.agents, by: \.id)
        for event in events where Self.includes(event) || event.category == "result" {
            // Main's project is a mutable default for future work. Its
            // workspace events have no immutable project binding.
            guard event.origin.taskID != "main" else { continue }
            let matches = agents[event.origin.conversationID] ?? []
            guard matches.count == 1, let source = matches.first,
                  source.target.homeID == event.origin.homeID, source.target.taskID == event.origin.taskID else {
                unmatched += 1
                continue
            }
            // A worker's project is fixed across transfers. Never infer one
            // from parentage, the project picker, prose or a folder name.
            guard let project = source.projectID, !project.isEmpty else { continue }
            buckets[project, default: []].append(event)
        }
        unbound = unmatched
        let gap = partial || unmatched > 0
        let ids = Set(state.projects.map(\.id)).union(buckets.keys)
        let scope = state.widgetScope
        groups = ids.sorted().compactMap { project -> Group? in
            let rows = buckets[project] ?? []
            let key = "widgets.visited." + Self.digest("\(scope.utf8.count):\(scope)" + project)
            let data = defaults.data(forKey: key)
            let visit = data.flatMap { try? JSONDecoder().decode(Visit.self, from: $0) }
            let previous = visit?.events ?? []
            // A result can be revoked or superseded after the visit. Its
            // presence still proves continuity, but it no longer counts as
            // verified and must not appear again as a new completion.
            var remaining = previous
            var seen = previous
            let updates = rows.filter { row in
                let identity = Self.digest(row.id)
                remaining.remove(identity)
                return Self.includes(row) && seen.insert(identity).inserted
            }
            let missing = (data != nil && visit == nil) || !remaining.isEmpty
            guard !updates.isEmpty || missing else { return nil }
            let name = state.projects.first { $0.id == project }?.displayName ?? WorkspaceLocation.label(project)
            return Group(id: project, name: name, events: updates, lastVisit: visit?.date,
                         missingHistory: gap || missing, key: key, seen: seen)
        }
        incomplete = gap || groups.contains(where: \.missingHistory)
    }

    private static func digest(_ value: String) -> String {
        Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
    }

    static func includes(_ event: NativeEvent) -> Bool {
        switch (event.category, event.kind) {
        case ("update", "failed"), ("update", "blocked"), ("update", "progress"),
             ("question", "question"), ("permission", "permission"),
             ("activity", "decision"), ("activity", "reply"), ("activity", "delivery"):
            return true
        case ("result", "result"):
            return event.verified && ["verified", "delivered"].contains(event.status)
        case ("activity", "note"):
            return ["completed", "failed", "interrupted"].contains(event.status)
        default:
            return false
        }
    }
}
