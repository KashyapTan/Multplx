import Foundation

struct CalendarWidgetQuery: Equatable, Sendable {
    enum Mode { case schedule, titles, calendars }

    let day: DateInterval
    let selected: Set<String>
    let mode: Mode

    static func day(containing date: Date, calendar: Calendar = .current) -> DateInterval? {
        calendar.dateInterval(of: .day, for: date)
    }

    func includes(_ id: String) -> Bool {
        mode != .calendars && selected.contains(id)
    }
}

struct CalendarWidgetCalendar: Identifiable, Sendable {
    let id: String
    let name: String
    let source: String
}

struct CalendarWidgetEvent: Sendable, Equatable {
    let start: Date
    let end: Date
    let allDay: Bool
    let free: Bool
    let title: String?
}

struct CalendarWidgetAgenda: Sendable {
    let calendars: [CalendarWidgetCalendar]
    let matchedCount: Int
    let events: [CalendarWidgetEvent]

    init(calendars: [CalendarWidgetCalendar] = [], matchedCount: Int = 0,
         events: [CalendarWidgetEvent] = [], day: DateInterval) {
        self.calendars = calendars
        self.matchedCount = matchedCount
        // EventKit expands recurrence. Keep occurrences distinct, even when they
        // share a series identifier. Both day and event ends are exclusive.
        self.events = events.filter {
            $0.start < day.end && $0.end >= $0.start && ($0.start >= day.start || $0.end > day.start)
        }.sorted {
            if $0.allDay != $1.allDay { return $0.allDay }
            if $0.start != $1.start { return $0.start < $1.start }
            return $0.end < $1.end
        }
    }

    func next(at now: Date) -> CalendarWidgetEvent? {
        Self.nextIndex(in: events, at: now).map { events[$0] }
    }

    static func nextIndex(in events: [CalendarWidgetEvent], at now: Date) -> Int? {
        events.firstIndex { !$0.allDay && $0.start > now }
    }

    // A gap is between timed commitments. All-day and "free" entries remain
    // on the agenda. Merge back-to-back or overlapping busy intervals.
    func nextGap(at now: Date, until end: Date) -> DateInterval? {
        var cursor = now
        for event in events where !event.allDay && !event.free && event.end > event.start && event.end > cursor {
            if event.start > cursor { return DateInterval(start: cursor, end: event.start) }
            cursor = max(cursor, event.end)
        }
        return cursor < end ? DateInterval(start: cursor, end: end) : nil
    }
}
