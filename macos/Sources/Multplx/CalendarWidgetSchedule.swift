import SwiftUI

/// Schedule presentation only. Calendar authorization and title visibility
/// stay with the mounted workspace, never with a date or a preview.
struct CalendarWidgetDay: View {
    let day: DateInterval
    let size: CGSize
    let agenda: CalendarWidgetAgenda?
    let showingTitles: Bool
    let move: (Int) -> Void
    let toggleTitles: () -> Void
    let choose: () -> Void

    private var compact: Bool {
        size.width >= 168 && size.height < 158 && (agenda?.matchedCount ?? 0) > 0
    }

    @ViewBuilder private var dateLabel: some View {
        ViewThatFits(in: .horizontal) {
            if !compact { Text(day.start, format: .dateTime.weekday().month().day().year()).fixedSize() }
            Text(day.start, format: .dateTime.weekday().month().day()).fixedSize()
            Text(day.start, format: .dateTime.month().day()).fixedSize()
            Text(day.start, format: .dateTime.month(.twoDigits).day())
        }
        .font(compact ? .callout.weight(.medium) : .headline)
        .frame(maxWidth: .infinity)
        .accessibilityLabel(Text(day.start, style: .date))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 1 : 6) {
            HStack(spacing: 2) {
                moveDay(-1)
                if compact && !Calendar.current.isDateInToday(day.start) {
                    Button { move(0) } label: { dateLabel.frame(minHeight: 22).contentShape(Rectangle()) }
                        .help("Return to today")
                        .accessibilityHint("Show today’s events")
                } else { dateLabel }
                moveDay(1)
                if compact { actions }
            }
            if let agenda, agenda.matchedCount > 0 {
                TimelineView(.everyMinute) { tick in
                    let now = tick.date
                    let today = day.start <= now && now < day.end
                    VStack(alignment: .leading, spacing: compact ? 1 : 6) {
                        if compact {
                            if today { availability(agenda, now: now, today: true) }
                        } else {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 4) {
                                    availability(agenda, now: now, today: today).fixedSize()
                                    Spacer(minLength: 0)
                                    actions
                                }
                                VStack(alignment: .leading, spacing: 4) {
                                    actions
                                    availability(agenda, now: now, today: today)
                                }
                            }
                        }
                        if agenda.events.isEmpty {
                            Text("No events scheduled").foregroundStyle(.secondary)
                        } else {
                            let remaining = agenda.events.filter { $0.end > now }
                            let past = agenda.events.filter { $0.end <= now }
                            rows(remaining, now: now, today: today)
                            if !past.isEmpty {
                                if today {
                                    DisclosureGroup("Earlier") { rows(past, now: now, today: false) }
                                } else {
                                    rows(past, now: now, today: false)
                                }
                            }
                        }
                    }
                }
            } else if !Calendar.current.isDateInToday(day.start) { todayButton }
        }
    }

    private func moveDay(_ offset: Int) -> some View {
        Button { move(offset) } label: {
            Image(systemName: offset < 0 ? "chevron.left" : "chevron.right")
                .frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .help(offset < 0 ? "Show the previous day" : "Show the next day")
        .accessibilityLabel(offset < 0 ? "Previous day" : "Next day")
    }

    private var todayButton: some View {
        Button("Today") { move(0) }.buttonStyle(.link).help("Return to today")
    }

    private var actions: some View {
        HStack(spacing: 4) {
            let label = showingTitles ? "Hide event titles" : "Show event titles"
            Button(action: toggleTitles) {
                Image(systemName: showingTitles ? "eye.slash" : "eye")
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .help(label).accessibilityLabel(label)
            Button(action: choose) {
                WidgetSymbol(.calendar, label: "Choose calendars")
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .accessibilityLabel("Choose calendars").help("Choose calendars")
        }
    }

    @ViewBuilder private func availability(_ agenda: CalendarWidgetAgenda, now: Date, today: Bool) -> some View {
        if !today {
            todayButton
        } else if !agenda.events.isEmpty {
            Group {
                if let gap = agenda.nextGap(at: now, until: day.end) {
                    let end = gap.end == day.end ? "midnight" : time(gap.end)
                    Text(gap.start == now ? "Free until \(end)" : "Free \(time(gap.start))–\(end)")
                } else {
                    Text("Busy until midnight")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            .help("Availability excludes all-day events and events marked free.")
        }
    }

    private func rows(_ events: [CalendarWidgetEvent], now: Date, today: Bool) -> some View {
        let next = today ? CalendarWidgetAgenda.nextIndex(in: events, at: now) : nil
        return ForEach(events.indices, id: \.self) { index in
            let event = events[index]
            let current = !event.allDay && event.start <= now && now < event.end
            let timing = current ? "Now" : next == index ? "Next" : ""
            Divider()
            VStack(alignment: .leading, spacing: compact ? 0 : 3) {
                let when = event.allDay ? "All day" : range(event)
                Text((timing.isEmpty ? "" : timing + "  ") + when + (event.free ? " (free)" : ""))
                    .font(compact ? .caption : .body)
                    .monospacedDigit().fontWeight(timing.isEmpty ? .regular : .semibold)
                if showingTitles {
                    let title = event.title ?? ""
                    let display = title.isEmpty ? "Untitled event" : title
                    Text(verbatim: display)
                        .font(compact ? .callout.weight(.medium) : .body)
                        .foregroundStyle(compact ? .primary : .secondary)
                        .lineLimit(compact ? 1 : nil)
                        .help(Text(verbatim: display))
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func range(_ event: CalendarWidgetEvent) -> String {
        let start = event.start < day.start ? "From yesterday" : time(event.start)
        let end = event.end > day.end ? "continues" : (event.end == day.end ? "midnight" : time(event.end))
        return "\(start) – \(end)"
    }

    private func time(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }
}
