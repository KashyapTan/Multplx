import SwiftUI

@MainActor struct StayAwakeWidget: View {
    let context: WidgetContext

    private var session: StayAwakeSession { context.workspace.widgets.awake }
    private var canStart: Bool {
        !context.workspace.demo && !context.workspace.widgets.quitting &&
            !MacAppUpdateLaunch.installing && !MacAppUpdateLaunch.handingOff
    }

    @State private var hours = "01"
    @State private var minutes = "00"
    @State private var pending: StayAwakePrompt?

    private var selected: StayAwakeDuration? {
        guard let hours = Int(hours), let minutes = Int(minutes) else { return nil }
        return StayAwakeDuration(hours: hours, minutes: minutes)
    }

    var body: some View {
        content
            .astraAlert(pending?.title ?? "Stay Awake", isPresented: Binding(
                get: { pending != nil }, set: { if !$0 { pending = nil } }
            ), presenting: pending) { prompt in
                Button("Cancel", role: .cancel) {}
                Button(prompt.action) {
                    guard canStart else { return }
                    session.confirm(prompt.request)
                }
            } message: { prompt in
                Text(prompt.message)
            }
    }

    @ViewBuilder private var content: some View {
        if session.cleanupUnconfirmed {
            if context.collapsed {
                if session.duration != nil, context.size.width >= 57 {
                    StayAwakeTimerBar(session: session)
                } else if context.size.width >= 46 {
                    Text(context.size.width >= 72 ? "Check sleep" : "Check")
                        .lineLimit(1).minimumScaleFactor(0.86)
                }
            } else {
                let compact = context.size.width < 245 || context.size.height < 190
                AstraScrollView {
                    StayAwakeRecovery(session: session, compact: compact)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else if let transition = session.transition {
            changing(transition)
        } else if let duration = session.duration {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                running(duration, remaining: session.remaining)
            }
        } else if context.collapsed {
            let duration = selected?.label ?? "Set time"
            ViewThatFits(in: .horizontal) {
                Text("Set for " + duration).fixedSize()
                Text(duration).lineLimit(1)
            }
            .foregroundStyle(.secondary)
            .accessibilityLabel("Stay Awake is off. Timer set to " + duration)
        } else {
            setup
        }
    }

    private var setup: some View {
        let short = context.size.height < 156
        return AstraScrollView {
            VStack(spacing: short ? 4 : 7) {
                StayAwakeDial(hours: $hours, minutes: $minutes, size: context.size)
                if let error = session.error { Text(error).foregroundStyle(.orange) }
                if selected == nil {
                    Text("Choose 0–23 hours and 0–59 minutes, at least one minute total.").font(.astra(.caption))
                }
                if context.size.height >= (sideBySide ? 115 : 172) { presets }
                controls(running: false)
            }
            .font(.astra(.callout))
            .frame(maxWidth: .infinity, minHeight: context.size.height)
        }
    }

    private var sideBySide: Bool { context.size.width >= 164 && context.size.height < 225 }

    private func proposal(closed: Bool) -> StayAwakePrompt? {
        guard canStart else { return nil }
        return StayAwakePrompt.propose(in: session, selected: selected, demo: context.workspace.demo, closed: closed)
    }

    private func controls(running: Bool) -> some View {
        let layout = sideBySide ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 7))
        return layout {
            StayAwakeModes(width: sideBySide ? min(92, context.size.width - 84) : context.size.width,
                           closed: session.closedLid, canSwitch: canStart && (running || selected != nil)) { closed in
                if closed { pending = proposal(closed: true) }
                else { session.restore() }
            }
            if running {
                Button { session.stop() } label: {
                    HStack(spacing: 6) {
                        if context.size.width >= 105 { AstraIcon("stop", size: 14) }
                        Text("Stop")
                    }.frame(maxWidth: .infinity)
                }
                .buttonStyle(AstraButtonStyle())
                .accessibilityLabel("Stop Stay Awake").help("Stop Stay Awake").accessibilityIdentifier("awake.stop")
            } else {
                startButton
            }
        }
    }

    @ViewBuilder private func changing(_ transition: StayAwakeSession.Transition) -> some View {
        let status = transition == .starting ? "Authorizing…" : "Checking sleep…"
        if context.collapsed {
            if session.duration != nil, context.size.width >= 57 {
                StayAwakeTimerBar(session: session)
            } else {
                Text(status).lineLimit(1).accessibilityLabel(status)
            }
        } else {
            AstraScrollView {
                VStack(spacing: 6) {
                    if session.duration != nil { StayAwakeTimerBar(session: session) }
                    Text(status).font(.astra(.callout))
                    if transition == .starting {
                        Button("Cancel") { StayAwakePrompt.cancelModeChange(in: session) }
                            .help("Cancel the timer change")
                            .accessibilityLabel("Cancel the timer change")
                    }
                }.frame(maxWidth: .infinity, minHeight: context.size.height)
            }
        }
    }

    private var startButton: some View {
        Button { pending = proposal(closed: false) } label: {
            HStack(spacing: 6) {
                if context.size.width >= 105 { AstraIcon("play", size: 14) }
                Text("Start")
            }.frame(maxWidth: .infinity)
        }
        .buttonStyle(AstraButtonStyle(primary: true))
        .disabled(!canStart || selected == nil)
        .accessibilityLabel("Start Stay Awake")
        .help(context.workspace.demo ? "Timers are unavailable in the sample workspace" : "Review and start the timer")
        .accessibilityIdentifier("awake.start")
    }

    private var presets: some View {
        let count = context.size.width < 154 ? 2 : 4
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: count)) {
            ForEach([15, 30, 60, 120], id: \.self) { value in
                Button {
                    hours = String(format: "%02d", value / 60)
                    minutes = String(format: "%02d", value % 60)
                } label: {
                    let chosen = selected?.seconds == value * 60
                    HStack(spacing: 5) {
                        if chosen { Circle().frame(width: 4, height: 4) }
                        Text(value < 60 ? "\(value)m" : "\(value / 60)h")
                    }
                    .font(.astra(size: 12, weight: chosen ? .semibold : .regular))
                    .foregroundStyle(chosen ? Color.primary : .secondary)
                    .frame(maxWidth: .infinity, minHeight: 23)
                    .contentShape(Rectangle())
                }
                .help("Set timer to \(value) minutes")
                .accessibilityLabel("Set timer to \(value) minutes")
                .accessibilityAddTraits(selected?.seconds == value * 60 ? .isSelected : [])
            }
        }
    }

    @ViewBuilder private func running(_ duration: StayAwakeDuration, remaining: Int) -> some View {
        if context.collapsed {
            HStack(spacing: 3) {
                timer(remaining).font(.astra(.caption))
                if context.size.width >= 57 { stopIcon }
            }
            .contextMenu { Button("Stop Stay Awake") { session.stop() } }
        } else {
            let dial = context.size.width >= 173 && context.size.height >= 225 && session.error == nil
            AstraScrollView {
                VStack(spacing: 6) {
                    if dial {
                        StayAwakeCountdown(size: context.size, remaining: remaining, duration: duration)
                    } else {
                        timer(remaining).font(context.compact ? .astra(.headline) : .astra(.title))
                        ProgressView(value: Double(remaining), total: Double(duration.seconds))
                            .accessibilityLabel("Time remaining")
                    }
                    controls(running: true)
                    if let error = session.error {
                        Text(error).font(.astra(.callout)).foregroundStyle(.orange)
                    } else if context.size.height >= 105 {
                        Text(session.closedLid ? "Sleep disabled for this Mac" : "Mac and display awake")
                            .font(.astra(.caption)).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: context.size.height)
            }
        }
    }

    private func timer(_ seconds: Int) -> some View {
        let time = StayAwakeDuration.countdown(seconds)
        let short = seconds > 3600 ? "\((seconds + 3599) / 3600)h"
            : seconds > 60 ? "\((seconds + 59) / 60)m" : "\(seconds)s"
        return Text(context.collapsed && context.size.width < 70 ? short : time)
            .monospacedDigit().fontWeight(.semibold).help(time + " remaining")
            .lineLimit(1).minimumScaleFactor(0.65)
            .accessibilityLabel("Stay Awake, \(time) remaining")
            .accessibilityIdentifier("awake.remaining")
    }

    private var stopIcon: some View {
        Button { session.stop() } label: {
            AstraIcon("stop", size: 16).frame(width: 22, height: 24).contentShape(Rectangle())
        }
        .accessibilityLabel("Stop Stay Awake").help("Stop Stay Awake").accessibilityIdentifier("awake.stop")
    }
}
