import EventKit
import Observation

/// Keep EventKit objects on one executor. A mounted, authorized widget reuses
/// its store. No event metadata goes to the workspace, host or preferences.
private actor CalendarWidgetStore {
    private lazy var store = EKEventStore()

    func read(_ query: CalendarWidgetQuery) -> CalendarWidgetAgenda? {
        guard !Task.isCancelled, EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return nil }
        let available = store.calendars(for: .event)
        if query.mode == .calendars {
            let choices = available.map {
                CalendarWidgetCalendar(id: $0.calendarIdentifier, name: $0.title, source: $0.source?.title ?? "")
            }.sorted {
                ($0.source, $0.name, $0.id) < ($1.source, $1.name, $1.id)
            }
            return CalendarWidgetAgenda(calendars: choices, day: query.day)
        }

        let selected = available.filter { query.includes($0.calendarIdentifier) }
        // Never give EventKit an empty calendar filter or fall back to all.
        guard !selected.isEmpty else { return CalendarWidgetAgenda(day: query.day) }
        guard !Task.isCancelled, EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return nil }
        let predicate = store.predicateForEvents(withStart: query.day.start, end: query.day.end, calendars: selected)
        let matches = store.events(matching: predicate)
        guard !Task.isCancelled else { return nil }
        let events = matches.compactMap { event -> CalendarWidgetEvent? in
            guard event.status != .canceled, let start = event.startDate, let end = event.endDate,
                  let id = event.calendar?.calendarIdentifier, query.includes(id) else { return nil }
            return CalendarWidgetEvent(start: start, end: end, allDay: event.isAllDay,
                                       free: event.availability == .free,
                                       title: query.mode == .titles ? event.title : nil)
        }
        return CalendarWidgetAgenda(matchedCount: selected.count, events: events, day: query.day)
    }
}

@MainActor
struct CalendarWidgetClient {
    var status: () -> EKAuthorizationStatus
    var prompt: () async -> Void
    var read: (CalendarWidgetQuery) async -> CalendarWidgetAgenda?

    static func live() -> Self {
        let reader = CalendarWidgetStore()
        return Self(status: { EKEventStore.authorizationStatus(for: .event) }, prompt: {
            _ = try? await EKEventStore().requestFullAccessToEvents()
        }, read: { await reader.read($0) })
    }
}

@MainActor @Observable
final class CalendarWidgetModel {
    private let scope: CalendarWidgetScope
    private let makeClient: () -> CalendarWidgetClient
    private var client: CalendarWidgetClient?
    private var promptID: UUID?
    private(set) var status: EKAuthorizationStatus?
    private(set) var mode: CalendarWidgetQuery.Mode = .schedule
    private(set) var agenda: CalendarWidgetAgenda?
    private(set) var revision = UUID()
    private(set) var failed = false

    init(makeClient: @escaping () -> CalendarWidgetClient, scope: CalendarWidgetScope) {
        self.scope = scope
        self.makeClient = makeClient
    }

    var prompting: Bool { promptID != nil }

    func setActive(_ active: Bool) {
        client = active && scope.current ? makeClient() : nil
        promptID = nil
        refresh(.schedule)
    }

    func requestAccess() async {
        guard let client, !prompting, scope.current else { return }
        let access = client.status()
        guard access == .notDetermined || access == .writeOnly else { refresh(.schedule); return }
        let token = UUID()
        promptID = token
        await client.prompt()
        guard promptID == token else { return }
        promptID = nil
        refresh(.schedule)
        failed = status == .notDetermined
    }

    func refresh(_ newMode: CalendarWidgetQuery.Mode? = nil) {
        revision = UUID()
        agenda = nil
        failed = false
        if !scope.current {
            client = nil
            promptID = nil
        }
        status = client?.status()
        mode = status == .fullAccess ? (newMode ?? mode) : .schedule
    }

    func load(_ query: CalendarWidgetQuery, revision token: UUID) async {
        guard let client, status == .fullAccess, token == revision, query.mode == mode,
              !Task.isCancelled else { return }
        guard scope.accepts(query), client.status() == .fullAccess else { refresh(.schedule); return }
        guard query.mode == .calendars || !query.selected.isEmpty else {
            agenda = CalendarWidgetAgenda(day: query.day)
            return
        }
        let result = await client.read(query)
        guard !Task.isCancelled, token == revision else { return }
        guard scope.accepts(query), client.status() == .fullAccess else { refresh(.schedule); return }
        agenda = result
        failed = result == nil
    }
}
