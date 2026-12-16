import EventKit
import SwiftUI
import Testing
@testable import Multplx

@Suite(.serialized) @MainActor
struct CalendarWidgetInteractionTests {
    private nonisolated static let sizes = [CGSize(width: 192, height: 152), CGSize(width: 456, height: 420)]

    @Test(arguments: sizes)
    func titlesStayPrivateUntilRevealedAndDisappearOnRevocation(size: CGSize) async throws {
        let name = "WidgetCalendar-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let scope = try #require(CalendarWidgetScope(defaults: defaults, currentHome: { "fixture" }))
        defaults.set(try JSONEncoder().encode(["events"]), forKey: scope.key)
        let day = try #require(CalendarWidgetQuery.day(containing: Date(timeIntervalSince1970: 0)))
        let title = "Orchid review"
        var access = EKAuthorizationStatus.fullAccess
        var reads: [CalendarWidgetQuery.Mode] = []
        let client = CalendarWidgetClient(status: { access }, prompt: {
            Issue.record("Displaying a day must not prompt")
        }, read: { query in
            reads.append(query.mode)
            // Supply the title even in schedule mode to exercise the view's own privacy boundary.
            let events = [
                CalendarWidgetEvent(start: day.start, end: day.end, allDay: true, free: false, title: title),
                CalendarWidgetEvent(start: day.start.addingTimeInterval(-60), end: day.end,
                                    allDay: false, free: true, title: nil)
            ]
            return CalendarWidgetAgenda(matchedCount: 1, events: events, day: query.day)
        })
        let model = CalendarWidgetModel(makeClient: { client }, scope: scope)
        model.setActive(true)
        defer { model.setActive(false) }
        func load() async {
            let query = CalendarWidgetQuery(day: day, selected: scope.selected, mode: model.mode)
            await model.load(query, revision: model.revision)
        }
        var offsets: [Int] = []
        var choosing = false
        func content() -> some View {
            CalendarWidgetDay(day: day, size: size, agenda: model.agenda, showingTitles: model.mode == .titles,
                              move: { offsets.append($0) }, toggleTitles: {
                model.refresh(model.mode == .titles ? .schedule : .titles)
            }, choose: { choosing = true })
            .buttonStyle(.plain).environment(\.accessibilityEnabled, true)
        }
        await load()
        let view = HostedView(content(), width: size.width, height: size.height)
        defer { view.close() }

        func exposes(_ text: String) -> Bool {
            view.widgetElements().contains { $0.value.contains(text) || $0.label.contains(text) || $0.help.contains(text) }
        }
        try await view.wait(for: "event times") { exposes("All day") && exposes("From yesterday – midnight (free)") }
        #expect(!exposes(title))
        #expect(!exposes("Untitled event"))
        try await view.pressWidget("Previous day")
        try await view.pressWidget("Next day")
        let today = try #require(view.widgetElements().first {
            $0.help == "Return to today" || $0.help == "Show today’s events"
        })
        try today.press()
        try await view.wait(for: "navigation callbacks") { offsets.count == 3 }
        #expect(offsets == [-1, 1, 0])
        try await view.pressWidget("Choose calendars")
        try await view.wait(for: "calendar selection callback") { choosing }

        for action in ["Show event titles", "Hide event titles", "Show event titles"] {
            let reveal = model.mode == .schedule
            try await view.pressWidget(action)
            try await view.wait(for: action) { model.mode == (reveal ? .titles : .schedule) }
            await load()
            view.host.rootView = content()
            try await view.wait(for: "updated title visibility") {
                exposes("All day") && exposes(title) == reveal && exposes("Untitled event") == reveal
            }
        }
        access = .denied
        model.refresh()
        await load()
        view.host.rootView = content()
        try await view.wait(for: "cleared day after access revocation") { !exposes("All day") && !exposes(title) }
        #expect(!exposes("Hide event titles"))
        #expect(!exposes("From yesterday"))
        #expect(model.agenda == nil)
        #expect(reads == [.schedule, .titles, .schedule, .titles])
    }

    @Test(arguments: sizes)
    func currentDayDistinguishesBusyFreeAndEmptySchedules(size: CGSize) async throws {
        // Keep timeline ticks well inside the interval, even when the test runs near midnight.
        let day = DateInterval(start: Date.now.addingTimeInterval(-43_200), duration: 86_400)
        func content(_ events: [CalendarWidgetEvent]) -> some View {
            let agenda = CalendarWidgetAgenda(matchedCount: 1, events: events, day: day)
            return CalendarWidgetDay(day: day, size: size, agenda: agenda, showingTitles: false,
                                     move: { _ in }, toggleTitles: {}, choose: {})
                .buttonStyle(.plain).environment(\.accessibilityEnabled, true)
        }
        let busy = CalendarWidgetEvent(start: day.start, end: day.end.addingTimeInterval(60),
                                       allDay: false, free: false, title: nil)
        let free = CalendarWidgetEvent(start: day.start, end: day.end, allDay: true, free: true, title: nil)
        let view = HostedView(content([busy]), width: size.width, height: size.height)
        defer { view.close() }
        func shows(_ text: String) -> Bool {
            view.widgetElements().contains { $0.value.contains(text) }
        }
        try await view.wait(for: "current commitment") { shows("Busy until midnight") && shows("continues") }
        #expect(shows("Now"))
        view.host.rootView = content([free])
        try await view.wait(for: "all-day event excluded from availability") { shows("Free until midnight") }
        #expect(shows("All day (free)"))
        view.host.rootView = content([])
        try await view.wait(for: "empty schedule") { shows("No events scheduled") }
        #expect(!shows("Free until midnight"))
        #expect(!shows("All day"))
    }
}
