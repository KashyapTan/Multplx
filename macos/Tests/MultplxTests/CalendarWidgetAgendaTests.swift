import Foundation
import Testing
@testable import Multplx

struct CalendarWidgetAgendaTests {
    private let start = Date(timeIntervalSinceReferenceDate: 0)
    private func hour(_ number: Int) -> Date { start.addingTimeInterval(Double(number * 3600)) }
    private var day: DateInterval { DateInterval(start: start, end: hour(24)) }

    private func event(_ from: Int, _ to: Int, allDay: Bool = false, free: Bool = false) -> CalendarWidgetEvent {
        CalendarWidgetEvent(start: hour(from), end: hour(to), allDay: allDay, free: free, title: "Series")
    }

    @Test func queryUsesLocalMidnightsAcrossDSTAndTimeZones() throws {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        for (month, date, duration) in [(3, 8, 23), (11, 1, 25)] {
            let components = DateComponents(year: 2026, month: month, day: date, hour: 12)
            let noon = try #require(local.date(from: components))
            let interval = try #require(CalendarWidgetQuery.day(containing: noon, calendar: local))
            #expect(local.component(.hour, from: interval.start) == 0)
            #expect(local.component(.hour, from: interval.end) == 0)
            #expect(interval.duration == Double(duration * 3600))
            var tokyo = local
            tokyo.timeZone = try #require(TimeZone(identifier: "Asia/Tokyo"))
            let other = try #require(CalendarWidgetQuery.day(containing: noon, calendar: tokyo))
            #expect(tokyo.component(.day, from: other.start) == date + 1)
        }
    }

    @Test func queryLimitsEventReadsToExplicitSelection() {
        let query = CalendarWidgetQuery(day: day, selected: ["work"], mode: .schedule)
        #expect(query.includes("work"))
        #expect(!query.includes("home"))
        #expect(!CalendarWidgetQuery(day: day, selected: [], mode: .titles).includes("work"))
        #expect(!CalendarWidgetQuery(day: day, selected: ["work"], mode: .calendars).includes("work"))
    }

    @Test func allDayAndRecurringOccurrencesRespectExclusiveBoundaries() {
        let events = [event(-24, 0, allDay: true), event(-24, 24, allDay: true), event(24, 48, allDay: true),
                      event(-1, 0), event(-2, 1), event(24, 25), event(11, 12), event(10, 11), event(23, 25)]
        let agenda = CalendarWidgetAgenda(events: events, day: day)
        #expect(agenda.events == [event(-24, 24, allDay: true), event(-2, 1), event(10, 11),
                                  event(11, 12), event(23, 25)])
        #expect(agenda.next(at: hour(1)) == event(10, 11))
        #expect(agenda.next(at: hour(10)) == event(11, 12))
        #expect(agenda.next(at: hour(23)) == nil)
        #expect(agenda.nextGap(at: hour(23), until: day.end) == nil)
    }

    @Test func nextLabelBelongsToOneTimedRowEvenWhenOccurrencesLookIdentical() {
        let events = [event(0, 24, allDay: true), event(1, 4), event(5, 6), event(5, 6)]
        #expect(CalendarWidgetAgenda.nextIndex(in: events, at: hour(2)) == 2)
        #expect(CalendarWidgetAgenda.nextIndex(in: events, at: hour(5)) == nil)
    }

    @Test func gapsMergeBusyIntervalsAndIgnorePastFreeAndAllDayEvents() {
        let agenda = CalendarWidgetAgenda(events: [
            event(0, 24, allDay: true), event(1, 2), event(8, 10), event(9, 11), event(11, 12),
            event(12, 13, free: true), event(13, 13), event(14, 15)
        ], day: day)
        #expect(agenda.nextGap(at: hour(2), until: day.end) == DateInterval(start: hour(2), end: hour(8)))
        #expect(agenda.nextGap(at: hour(9), until: day.end) == DateInterval(start: hour(12), end: hour(14)))
        #expect(agenda.nextGap(at: hour(17), until: day.end) == DateInterval(start: hour(17), end: day.end))
        #expect(agenda.next(at: hour(17)) == nil)
    }
}
