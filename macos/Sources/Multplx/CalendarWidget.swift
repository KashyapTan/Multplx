import EventKit
import SwiftUI

@MainActor
struct CalendarWidget: View {
    let context: WidgetContext
    @Environment(\.scenePhase) private var phase
    @State private var locked = false
    @State private var asleep = false
    @State private var switchedOut = false

    private var workspace: NotificationCenter { NSWorkspace.shared.notificationCenter }

    static func available(demo: Bool, info: [String: Any]?) -> Bool {
        guard !demo, let channel = info?["MultplxChannel"] as? String,
              let usage = info?["NSCalendarsFullAccessUsageDescription"] as? String else { return false }
        return ["release", "development", "homebrew"].contains(channel) && !usage.isEmpty
    }

    static func visible(collapsed: Bool, active: Bool, locked: Bool, asleep: Bool, switchedOut: Bool) -> Bool {
        !collapsed && active && !locked && !asleep && !switchedOut
    }

    var body: some View {
        Group {
            if context.collapsed {
                TimelineView(.everyMinute) { tick in
                    ViewThatFits(in: .horizontal) {
                        Text(tick.date, format: .dateTime.weekday().month().day()).fixedSize()
                        Text(tick.date, format: .dateTime.month().day()).fixedSize()
                        Text(tick.date, format: .dateTime.day())
                    }
                }
            } else if !Self.available(demo: context.workspace.demo, info: Bundle.main.infoDictionary) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(Date.now, format: .dateTime.weekday(.wide).month().day()).font(.astra(.headline))
                    Text("Events unavailable in this session.").foregroundStyle(.secondary)
                }
            } else if !Self.visible(collapsed: context.collapsed, active: phase == .active,
                                    locked: locked, asleep: asleep, switchedOut: switchedOut) {
                Text("Calendar hidden").foregroundStyle(.secondary)
            } else if let scope = CalendarWidgetScope(workspace: context.workspace) {
                CalendarWidgetContent(scope: scope, size: context.size).id(scope.id).privacySensitive()
            } else {
                Text("Calendar needs a live workspace.").foregroundStyle(.secondary)
            }
        }
        .onReceive(workspace.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in asleep = true }
        .onReceive(workspace.publisher(for: NSWorkspace.screensDidWakeNotification)) { _ in asleep = false }
        .onReceive(workspace.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in switchedOut = true }
        .onReceive(workspace.publisher(for: NSWorkspace.sessionDidBecomeActiveNotification)) { _ in switchedOut = false }
        // Also cover manual screen locks that do not put the display to sleep.
        .onReceive(DistributedNotificationCenter.default().publisher(for: .init("com.apple.screenIsLocked"))) { _ in
            locked = true
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: .init("com.apple.screenIsUnlocked"))) { _ in
            locked = false
        }
    }
}

@MainActor
private struct CalendarWidgetContent: View {
    let scope: CalendarWidgetScope
    let size: CGSize
    @State private var model: CalendarWidgetModel
    @State private var date: Date?
    @AppStorage private var preference: Data

    init(scope: CalendarWidgetScope, size: CGSize) {
        self.size = size
        self.scope = scope
        _model = State(initialValue: CalendarWidgetModel(makeClient: CalendarWidgetClient.live, scope: scope))
        _preference = AppStorage(wrappedValue: Data(), scope.key, store: scope.defaults)
    }

    private var selected: Set<String> { CalendarWidgetScope.decode(preference) }

    var body: some View {
        let revision = model.revision
        let day = CalendarWidgetQuery.day(containing: date ?? .now)
        AstraScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if model.status == .fullAccess, let day {
                    if model.mode == .calendars {
                        choices
                    } else {
                        schedule(day: day)
                    }
                } else {
                    access
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { model.setActive(true) }
        .onDisappear { model.setActive(false) }
        .task(id: revision) {
            guard let day, model.status == .fullAccess else { return }
            let query = CalendarWidgetQuery(day: day, selected: selected, mode: model.mode)
            await model.load(query, revision: revision)
        }
        .onChange(of: preference) {
            if model.mode != .calendars { model.refresh(.schedule) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)
            .debounce(for: .milliseconds(250), scheduler: RunLoop.main)) { _ in model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            date = nil
            model.refresh(.schedule)
        }
    }

    @ViewBuilder private var access: some View {
        Text(Date.now, format: .dateTime.weekday(.wide).month().day()).font(.astra(.headline))
        switch model.status {
        case .notDetermined, .writeOnly:
            Text("Read events from Apple Calendar on this Mac. Full Access lets apps read and write. Multplx only reads.")
            if model.failed { Text("Access request failed. Try again.") }
            if model.status == .writeOnly {
                Text("Write-only access can’t show events.")
                settings
            }
            Button(model.prompting ? "Waiting for access…" : "Request Calendar access…") {
                Task { await model.requestAccess() }
            }
            .astraButtonStyle(.bordered).disabled(model.prompting)
        case .denied:
            Text("Calendar access is off. To read events, allow Full Access for Multplx.")
            settings
        case .restricted:
            Text("Calendar access is restricted on this Mac.")
        default:
            Text("Calendar unavailable").foregroundStyle(.secondary)
        }
    }

    private var settings: some View {
        Text("System Settings → Privacy & Security → Calendars").font(.astra(.callout)).foregroundStyle(.secondary)
    }

    @ViewBuilder private var choices: some View {
        HStack {
            Button("Done") { model.refresh(.schedule) }.astraButtonStyle(.bordered)
            if !selected.isEmpty {
                Button("Clear selection") { if scope.current { preference = Data() } }.astraButtonStyle(.link)
            }
        }
        Text("Choose calendars").font(.astra(.headline))
        if let agenda = model.agenda {
            if agenda.calendars.isEmpty {
                Text("Add a calendar in Apple Calendar on this Mac.")
            }
            ForEach(agenda.calendars) { choice in
                Toggle(isOn: Binding(get: { selected.contains(choice.id) }, set: { on in
                    guard scope.current else { return }
                    var updated = selected
                    if on { updated.insert(choice.id) } else { updated.remove(choice.id) }
                    if let data = try? JSONEncoder().encode(updated) { preference = data }
                })) {
                    VStack(alignment: .leading) {
                        Text(choice.name)
                        Text(choice.source).font(.astra(.caption)).foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.checkbox).astraControlHover()
            }
        } else { loading }
    }

    @ViewBuilder private func schedule(day: DateInterval) -> some View {
        CalendarWidgetDay(day: day, size: size, agenda: model.agenda, showingTitles: model.mode == .titles) { offset in
            date = offset == 0 ? nil : Calendar.current.date(byAdding: .day, value: offset, to: day.start)
            if let date, Calendar.current.isDateInToday(date) { self.date = nil }
            model.refresh()
        } toggleTitles: {
            model.refresh(model.mode == .titles ? .schedule : .titles)
        } choose: {
            model.refresh(.calendars)
        }
        if let agenda = model.agenda {
            if agenda.matchedCount == 0 {
                if !selected.isEmpty { Text("Selected calendars unavailable.") }
                Button("Choose calendars…") { model.refresh(.calendars) }.astraButtonStyle(.bordered)
            } else if agenda.matchedCount < selected.count {
                Text("Some selected calendars are unavailable.").font(.astra(.caption))
            }
        } else { loading }
    }

    @ViewBuilder private var loading: some View {
        if model.failed {
            Text("Couldn’t read Calendar.")
            Button("Retry") { model.refresh() }.astraButtonStyle(.link)
        } else {
            Text("Reading Calendar…").foregroundStyle(.secondary)
        }
    }
}
