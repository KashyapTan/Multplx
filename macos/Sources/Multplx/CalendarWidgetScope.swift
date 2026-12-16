import Foundation

/// macOS grants access to the application. A person's calendar choices are
/// narrower than that grant and belong to exactly one live workspace.
@MainActor
struct CalendarWidgetScope {
    struct ID: Hashable {
        let homeID: String
        let store: ObjectIdentifier
    }

    let id: ID
    let defaults: UserDefaults
    private let currentHome: () -> String?

    init?(workspace: Workspace) {
        self.init(defaults: workspace.widgetDefaults) {
            guard !workspace.demo, workspace.host.hasLiveSnapshot else { return nil }
            return workspace.host.snapshot?.homeID
        }
    }

    init?(defaults: UserDefaults, currentHome: @escaping () -> String?) {
        guard let homeID = currentHome(), !homeID.isEmpty else { return nil }
        id = ID(homeID: homeID, store: ObjectIdentifier(defaults))
        self.defaults = defaults
        self.currentHome = currentHome
    }

    var key: String { "orbit.calendar.selection.v1." + id.homeID }
    var current: Bool { currentHome() == id.homeID }

    static func decode(_ data: Data) -> Set<String> {
        (try? JSONDecoder().decode(Set<String>.self, from: data)) ?? []
    }

    var selected: Set<String> {
        guard current, let data = defaults.data(forKey: key) else { return [] }
        return Self.decode(data)
    }

    func accepts(_ query: CalendarWidgetQuery) -> Bool {
        current && (query.mode == .calendars || query.selected == selected)
    }
}
