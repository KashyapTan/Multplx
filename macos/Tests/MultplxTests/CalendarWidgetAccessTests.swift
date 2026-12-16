import EventKit
import Testing
@testable import Multplx

@MainActor
private final class CalendarFixture {
    private let suite = "CalendarWidgetTests." + UUID().uuidString
    var access = EKAuthorizationStatus.notDetermined
    var requests = 0
    var reads: [CalendarWidgetQuery] = []
    var duringPrompt: () -> Void = {}
    var duringRead: () -> Void = {}
    let day = DateInterval(start: Date(timeIntervalSince1970: 0), duration: 86_400)

    func makeModel() throws -> CalendarWidgetModel {
        let defaults = try #require(UserDefaults(suiteName: suite))
        let scope = try #require(CalendarWidgetScope(defaults: defaults, currentHome: { "fixture" }))
        try select(["one"])
        return CalendarWidgetModel(makeClient: makeClient, scope: scope)
    }

    func select(_ ids: Set<String>) throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        let key = try #require(CalendarWidgetScope(defaults: defaults, currentHome: { "fixture" })?.key)
        defaults.set(try JSONEncoder().encode(ids), forKey: key)
    }

    func cleanUp() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    func makeClient() -> CalendarWidgetClient {
        CalendarWidgetClient(status: { self.access }, prompt: {
            self.requests += 1
            self.duringPrompt()
        }, read: { query in
            self.reads.append(query)
            self.duringRead()
            return CalendarWidgetAgenda(matchedCount: 1, events: [
                CalendarWidgetEvent(start: query.day.start, end: query.day.end, allDay: true,
                                    free: false, title: query.mode == .titles ? "Private" : nil)
            ], day: query.day)
        })
    }

    func load(_ model: CalendarWidgetModel, selected: Set<String> = ["one"]) async {
        let query = CalendarWidgetQuery(day: day, selected: selected, mode: model.mode)
        await model.load(query, revision: model.revision)
    }
}

@MainActor
struct CalendarWidgetAccessTests {
    @Test func noLiveClientForDemoTestsMissingUsageOrHiddenContent() {
        let info = ["MultplxChannel": "release", "NSCalendarsFullAccessUsageDescription": "Read events"]
        #expect(CalendarWidget.available(demo: false, info: info))
        #expect(!CalendarWidget.available(demo: true, info: info))
        #expect(!CalendarWidget.available(demo: false, info: ["MultplxChannel": "release"]))
        #expect(!CalendarWidget.available(demo: false, info: info.merging(["MultplxChannel": "testing"]) { _, new in new }))
        for condition in 0..<5 {
            #expect(!CalendarWidget.visible(collapsed: condition == 0, active: condition != 1,
                                            locked: condition == 2, asleep: condition == 3, switchedOut: condition == 4))
        }
    }

    @Test func passiveRefreshDoesNotPromptAndNonFullStatusesNeverRead() async throws {
        for status: EKAuthorizationStatus in [.restricted, .denied, .writeOnly, .notDetermined] {
            let fake = CalendarFixture()
            fake.access = status
            defer { fake.cleanUp() }
            let model = try fake.makeModel()
            model.setActive(true)
            model.refresh()
            await fake.load(model)
            #expect(fake.requests == 0 && fake.reads.isEmpty)
            await model.requestAccess()
            #expect(fake.requests == (status == .notDetermined || status == .writeOnly ? 1 : 0))
            #expect(model.status == status && model.agenda == nil)
        }
    }

    @Test func requestThenSelectThenRevealAndDisable() async throws {
        let fake = CalendarFixture()
        defer { fake.cleanUp() }
        let model = try fake.makeModel()
        model.setActive(true)
        fake.duringPrompt = { [weak fake] in fake?.access = .fullAccess }
        await model.requestAccess()
        try fake.select([])
        await fake.load(model, selected: [])
        #expect(fake.reads.isEmpty)
        model.refresh(.calendars)
        await fake.load(model, selected: [])
        #expect(fake.reads.first?.mode == .calendars)
        try fake.select(["one"])
        model.refresh(.schedule)
        await fake.load(model)
        #expect(model.agenda?.events.count == 1)
        #expect(model.agenda?.events.first?.title == nil)
        model.refresh(.titles)
        await fake.load(model)
        #expect(model.agenda?.events.first?.title == "Private")
        model.setActive(false)
        await fake.load(model)
        #expect(model.status == nil && model.mode == .schedule && model.agenda == nil)
        #expect(fake.reads.count == 3)
    }

    @Test func stalePromptDoesNotRestartAfterDisable() async throws {
        let fake = CalendarFixture()
        defer { fake.cleanUp() }
        let model = try fake.makeModel()
        model.setActive(true)
        fake.duringPrompt = { [weak model, weak fake] in
            model?.setActive(false)
            fake?.access = .fullAccess
        }
        await model.requestAccess()
        #expect(model.status == nil && !model.prompting)
        #expect(fake.reads.isEmpty)
    }

    @Test func staleReadCannotResurfaceAfterDisableSelectionChangeOrRevocation() async throws {
        for change in 0..<3 {
            let fake = CalendarFixture()
            fake.access = .fullAccess
            defer { fake.cleanUp() }
            let model = try fake.makeModel()
            model.setActive(true)
            model.refresh(.titles)
            fake.duringRead = { [weak model, weak fake] in
                switch change {
                case 0: model?.setActive(false)
                case 1: model?.refresh(.schedule)
                default: fake?.access = .denied
                }
            }
            await fake.load(model)
            #expect(fake.reads.count == 1)
            #expect(model.agenda == nil && model.mode == .schedule)
            if change == 2 { #expect(model.status == .denied) }
        }
    }
}

extension CalendarWidgetAccessTests {
    @Test func homeSwitchDropsATitlesAndNeverInheritsGlobalOrASelectionInB() async throws {
        let suite = "CalendarWidgetTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = try JSONEncoder().encode(["one"])
        defaults.set(old, forKey: "Multplx.calendar.selectedIDs")
        var home: String? = nil
        #expect(CalendarWidgetScope(defaults: defaults, currentHome: { home }) == nil)
        home = "A"
        let a = try #require(CalendarWidgetScope(defaults: defaults, currentHome: { home }))
        #expect(a.selected.isEmpty)
        defaults.set(old, forKey: a.key)
        let fake = CalendarFixture()
        fake.access = .fullAccess
        let first = CalendarWidgetModel(makeClient: fake.makeClient, scope: a)
        first.setActive(true)
        first.refresh(.titles)
        await fake.load(first, selected: a.selected)
        #expect(first.agenda?.events.first?.title == "Private")
        fake.duringRead = { home = "B" }
        await fake.load(first, selected: a.selected)
        #expect(first.agenda == nil && first.status == nil && first.mode == .schedule)
        #expect(a.selected.isEmpty)
        let b = try #require(CalendarWidgetScope(defaults: defaults, currentHome: { home }))
        #expect(a.id != b.id && a.key != b.key && b.selected.isEmpty)
        let second = CalendarWidgetModel(makeClient: fake.makeClient, scope: b)
        second.setActive(true)
        await fake.load(second, selected: b.selected)
        await fake.load(second, selected: ["one"])
        #expect(fake.reads.count == 2)
        defaults.set(try JSONEncoder().encode(["two"]), forKey: b.key)
        await fake.load(second, selected: b.selected)
        #expect(fake.reads.last?.selected == ["two"])
        #expect(second.agenda?.events.first?.title == nil)
        home = "A"
        #expect(a.selected == ["one"] && b.selected.isEmpty)
    }

    @Test func homeSwitchWhileGrantingAndSelectionChangeDuringReadInvalidateResults() async throws {
        let suite = "CalendarWidgetTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var home = "A"
        let scope = try #require(CalendarWidgetScope(defaults: defaults, currentHome: { home }))
        defaults.set(try JSONEncoder().encode(["one"]), forKey: scope.key)
        let fake = CalendarFixture()
        let model = CalendarWidgetModel(makeClient: fake.makeClient, scope: scope)
        model.setActive(true)
        fake.duringPrompt = { [weak fake] in
            home = "B"
            fake?.access = .fullAccess
        }
        await model.requestAccess()
        await fake.load(model)
        #expect(model.status == nil && fake.reads.isEmpty)
        home = "A"
        model.setActive(true)
        model.refresh(.titles)
        fake.duringRead = { defaults.removeObject(forKey: scope.key) }
        await fake.load(model)
        #expect(model.agenda == nil && model.mode == .schedule)
        #expect(scope.selected.isEmpty)
    }
}
