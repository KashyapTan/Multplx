import Foundation
import Observation

@MainActor @Observable final class ReviewGroupsStore {
    private var loadedScope: String?
    private var loadedGroups: [ReviewGroup] = []
    private var loadedKey: String?
    private var loadedDamaged = false

    // Selection can change before the observation callback reloads defaults.
    private var currentScope: Bool { loadedScope != nil && loadedScope == host?.snapshot?.widgetScope }
    var groups: [ReviewGroup] { currentScope ? loadedGroups : [] }
    var storageKey: String? { currentScope ? loadedKey : nil }
    var damaged: Bool { currentScope && loadedDamaged }
    private var progress: [UUID: ReviewProgress] = [:]
    private var projected: Revision?
    private let defaults: UserDefaults
    @ObservationIgnored private weak var host: NativeHostStore?
    @ObservationIgnored private weak var notices: Notices?
    @ObservationIgnored private var enabled = { false }
    @ObservationIgnored private var stale = { true }
    @ObservationIgnored private var reading: Task<Void, Never>?

    private struct Revision: Equatable {
        let owner, home: String
        let cursor: UInt64
        init(_ snapshot: NativeHostSnapshot) {
            owner = snapshot.ownerID
            home = snapshot.widgetScope
            cursor = snapshot.cursor
        }
    }

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var isEnabled: Bool { enabled() }

    func bind(_ workspace: Workspace, enabled: @escaping () -> Bool) {
        guard !workspace.demo else { return }
        bind(host: workspace.host, notices: workspace.notices, enabled: enabled,
             stale: { [weak workspace] in workspace?.store.isStale != false })
    }

    func bind(host: NativeHostStore, notices: Notices, enabled: @escaping () -> Bool,
              stale: @escaping () -> Bool) {
        self.host = host
        self.notices = notices
        self.enabled = enabled
        self.stale = stale
        observe()
    }

    /// While disabled only the setting is observed. No page reader runs.
    /// While enabled, one cancellable pass joins the selected tasks at the
    /// same live cursor, including when the window is closed or collapsed.
    private func observe() {
        let active = withObservationTracking {
            if enabled() {
                _ = host?.snapshot
                _ = host?.isReady
                _ = stale()
                return true
            }
            return false
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        if active {
            if let snapshot = live, projected == Revision(snapshot),
               !progress.values.contains(where: \.unavailable) { return }
            refresh()
        } else if loadedKey != nil {
            reset()
            loadedScope = nil
            loadedKey = nil
            loadedGroups = []
            loadedDamaged = false
            if let host, host.isReady, let snapshot = host.snapshot, let counts = snapshot.inboxCounts {
                notices?.updateResults(home: snapshot.homeID, unread: counts.results)
            } else { notices?.clearReviewGroups() }
        }
    }

    private func reset() {
        reading?.cancel()
        reading = nil
        projected = nil
        progress = [:]
    }

    private var live: NativeHostSnapshot? {
        guard enabled(), let host, host.isReady, !stale() else { return nil }
        return host.snapshot
    }

    func status(_ group: ReviewGroup) -> ReviewProgress? {
        guard let current = live, projected == Revision(current),
              groups.contains(where: { $0.id == group.id && $0.pins == group.pins }) else { return nil }
        return progress[group.id]
    }

    /// While pages catch up, show the previous result for these exact pins.
    /// Only status and destination may establish a verified delivery.
    func displayedStatus(_ group: ReviewGroup) -> ReviewProgress? {
        guard enabled(), let host, host.hasLiveSnapshot, let snapshot = host.snapshot,
              currentScope, projected?.owner == snapshot.ownerID, projected?.home == snapshot.widgetScope,
              groups.contains(where: { $0.id == group.id && $0.pins == group.pins }),
              let previous = progress[group.id], previous.members.count == group.pins.count else { return nil }
        if projected == Revision(snapshot) { return previous }
        guard group.pins.allSatisfy({ $0.match(in: snapshot) != nil }) else { return nil }
        return previous
    }

    func destination(for route: String) -> ReviewGroup? {
        guard route.hasPrefix(ReviewProgress.routePrefix), let current = live, let host, let storageKey,
              storageKey == ReviewGroup.storageKey(home: host.home, homeID: current.widgetScope),
              projected == Revision(current) else { return nil }
        return groups.first { group in
            progress[group.id]?.alert(for: group, storageKey: storageKey)?.inboxRoute == route
        }
    }

    func openNotice(_ route: String, in workspace: Workspace) -> Bool {
        guard workspace.reviewGroups === self, workspace.host === host,
              let group = destination(for: route), let storageKey else { return false }
        workspace.showReviewGroup(group, key: storageKey, noticeRoute: route)
        return true
    }

    func save(_ pins: [ReviewPin], replacing group: ReviewGroup?, in key: String) -> Bool {
        guard let current = live, !damaged, key == storageKey, let host,
              key == ReviewGroup.storageKey(home: host.home, homeID: current.widgetScope),
              pins.allSatisfy({ pin in
                  guard let agent = pin.match(in: current) else { return false }
                  return ReviewMember.selectable(agent, in: current)
              }) else { return false }
        var next = groups
        if let group {
            guard let index = next.firstIndex(where: { $0.id == group.id }) else { return false }
            if Set(group.pins) == Set(pins) { return true }
            next.remove(at: index)
        }
        // Persist a known wait before starting the first asynchronous read.
        // Completed tasks may still await parent delivery. Older hosts
        // omit that distinction, so leave ambiguous results in the Inbox.
        let watching = pins.contains { pin in
            guard let agent = pin.match(in: current) else { return false }
            return agent.parentDelivered.map { !$0 } ?? (agent.state != "completed")
        }
        next.append(ReviewGroup(id: UUID(), pins: pins, watched: watching))
        guard ReviewGroup.valid(next) else { return false }
        persist(next)
        refresh()
        return true
    }

    func remove(_ group: ReviewGroup) {
        guard let current = live, let host,
              storageKey == ReviewGroup.storageKey(home: host.home, homeID: current.widgetScope),
              groups.contains(where: { $0.id == group.id }) else { return }
        persist(groups.filter { $0.id != group.id })
        refresh()
    }

    private func persist(_ next: [ReviewGroup]) {
        guard let storageKey, let data = try? JSONEncoder().encode(next) else { return }
        defaults.set(data, forKey: storageKey)
        loadedGroups = next
    }

    func refresh() {
        if currentScope, host?.hasLiveSnapshot == true, isEnabled {
            reading?.cancel()
            reading = nil
            if host?.isReady == false { return }
        } else {
            reset()
        }
        guard let host, let snapshot = live else {
            reset()
            notices?.clearReviewGroups()
            return
        }
        let key = ReviewGroup.storageKey(home: host.home, homeID: snapshot.widgetScope)
        if key != storageKey {
            loadedScope = snapshot.widgetScope
            loadedKey = key
            let data = defaults.data(forKey: key)
            let decoded = data.flatMap { try? JSONDecoder().decode([ReviewGroup].self, from: $0) }
            loadedDamaged = data != nil && decoded.map(ReviewGroup.valid) != true
            loadedGroups = loadedDamaged ? [] : decoded ?? []
        }
        guard !groups.isEmpty else {
            reset()
            if let counts = snapshot.inboxCounts {
                notices?.updateResults(home: snapshot.homeID, unread: counts.results)
            } else { notices?.clearReviewGroups() }
            return
        }
        let revision = Revision(snapshot)
        reading = Task { [weak self, weak host, groups] in
            guard let host else { return }
            var checked = [UUID: ReviewProgress]()
            for group in groups {
                var members = [ReviewMember]()
                for pin in group.pins {
                    guard !Task.isCancelled, self?.live.map(Revision.init) == revision else { return }
                    var feed: NativeEventFeed?
                    if let agent = pin.match(in: snapshot), ReviewMember.selectable(agent, in: snapshot) {
                        let page = NativeEventFeed(host: host, target: agent.target)
                        await page.refresh(category: "result")
                        if page.isCurrent { feed = page }
                    }
                    members.append(.evaluate(pin, in: snapshot, task: feed?.task, rows: feed?.rows ?? []))
                }
                checked[group.id] = ReviewProgress(members: members)
            }
            guard !Task.isCancelled, self?.live.map(Revision.init) == revision else { return }
            self?.publish(checked, snapshot: snapshot)
        }
    }

    private func publish(_ checked: [UUID: ReviewProgress], snapshot: NativeHostSnapshot) {
        guard let storageKey else { return }
        progress = checked
        let revision = Revision(snapshot)
        projected = revision
        var next = groups
        var excluded = Set<String>()
        var alerts = [WorkspaceNotice]()
        for index in next.indices {
            guard let result = checked[next[index].id], !result.unavailable else { continue }
            if !result.ready { next[index].watched = true }
            // Never consume or reset the ordinary alert for a group first
            // observed ready without a verified wait, including on restart.
            guard next[index].watched else { continue }
            if let alert = result.alert(for: next[index], storageKey: storageKey) { alerts.append(alert) }
            excluded.formUnion(result.groupedUnread)
        }
        if next != groups { persist(next) }
        let unread = snapshot.inboxCounts?.results ?? 0
        notices?.updateResults(home: snapshot.homeID, unread: max(0, unread - excluded.count),
                               reviews: alerts, current: { [weak self] in
            self?.projected == revision && self?.live.map(Revision.init) == revision
        })
    }
}
