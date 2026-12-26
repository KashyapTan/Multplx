import Foundation

/// Only the ungrouped section has no group ID. Memberships can overlap, so
/// the result count is based on checkouts, not on the number of visible rows.
struct ProjectDirectory {
    enum Filter: Equatable {
        case all, selected, grouped, ungrouped, group(String)
    }

    struct Section: Identifiable {
        let group: NativeProjectGroup?
        let projects: [NativeProject]
        var id: String? { group?.id }
        var name: String { group?.name ?? "Ungrouped" }
    }

    let sections: [Section]
    let projects: [NativeProject]
    private let duplicates: Set<String>

    func disambiguation(_ project: NativeProject) -> String? {
        guard duplicates.contains(project.displayName.lowercased()) else { return nil }
        return (project.path as NSString).abbreviatingWithTildeInPath
    }

    init(projects: [NativeProject], groups: [NativeProjectGroup], selectedID: String?,
         search: String, filter: Filter) {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        duplicates = Set(Dictionary(grouping: projects) { $0.displayName.lowercased() }
            .compactMap { $0.value.count > 1 ? $0.key : nil })
        var memberships = [String: Set<String>]()
        var matchingGroups = Set<String>()
        for group in groups {
            for id in group.projectIDs { memberships[id, default: []].insert(group.id) }
            if !query.isEmpty, group.name.localizedStandardContains(query) { matchingGroups.insert(group.id) }
        }

        let matches = projects.filter { project in
            let ids = memberships[project.id] ?? []
            switch filter {
            case .selected where project.id != selectedID: return false
            case .grouped where ids.isEmpty: return false
            case .ungrouped where !ids.isEmpty: return false
            case .group(let id) where !ids.contains(id): return false
            default: break
            }
            return query.isEmpty || project.id == query || project.name.localizedStandardContains(query)
                || project.path.localizedStandardContains(query) || !ids.isDisjoint(with: matchingGroups)
        }.sorted { first, second in
            let order = first.displayName.localizedStandardCompare(second.displayName)
            return order == .orderedSame ? first.id < second.id : order == .orderedAscending
        }
        self.projects = matches

        var byGroup = [String: [NativeProject]]()
        var ungrouped = [NativeProject]()
        for project in matches {
            if let ids = memberships[project.id] {
                for id in ids { byGroup[id, default: []].append(project) }
            } else {
                ungrouped.append(project)
            }
        }
        var result = [Section]()
        for group in groups {
            if case .group(let id) = filter, group.id != id { continue }
            let members = byGroup[group.id] ?? []
            // Empty groups remain manageable, including just after creation.
            if !members.isEmpty || (query.isEmpty && (filter == .all || filter == .group(group.id))) {
                result.append(Section(group: group, projects: members))
            }
        }
        if !ungrouped.isEmpty { result.append(Section(group: nil, projects: ungrouped)) }
        sections = result
    }
}
