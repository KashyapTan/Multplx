import ScrollChrome
import SwiftUI

/// The selected button reflects the confirmed mode. Asking for a switch
/// never changes the selected state while authorization is pending.
struct StayAwakeModes: View {
    let width: CGFloat
    let closed: Bool
    let canSwitch: Bool
    let change: (Bool) -> Void

    var body: some View {
        HStack(spacing: 8) {
            if width >= 145 { line }
            HStack(spacing: 2) {
                mode(false)
                mode(true)
            }
            .padding(2)
            .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Lid mode")
            if width >= 145 { line }
        }
    }

    private var line: some View {
        Rectangle().fill(.primary.opacity(0.15)).frame(height: 1)
    }

    private func mode(_ option: Bool) -> some View {
        let selected = option == closed
        let help = option ? "Review a timer that keeps this Mac awake with the lid closed" :
            closed ? "Restore sleep when the lid closes and keep the timer running" : "Use the normal timer with the lid open"
        return Button {
            if !selected { change(option) }
        } label: {
            AstraIcon(option ? "lid-closed" : "lid-open", size: 20)
                .frame(width: width >= 90 ? 43 : 32, height: 26)
                .foregroundStyle(selected ? AstraStyle.base : AstraStyle.muted)
                .background(selected ? AstraStyle.text : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .astraButtonStyle(.plain)
        .disabled(!canSwitch)
        .accessibilityLabel(option ? "Closed lid" : "Open lid")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(option ? "awake.closedLid" : "awake.openLid")
        .help(help)
    }
}

struct StayAwakePrompt {
    let request: StayAwakeSession.Request
    let switching: Bool

    @MainActor static func propose(in session: StayAwakeSession, selected: StayAwakeDuration?, demo: Bool, closed: Bool) -> Self? {
        let running = session.duration
        guard let duration = running ?? selected,
              let request = session.propose(duration, demo: demo, closedLid: closed) else { return nil }
        return Self(request: request, switching: running != nil)
    }

    @MainActor static func cancelModeChange(in session: StayAwakeSession) {
        guard session.transition == .starting else { return }
        session.restore()
    }

    var title: String {
        request.closedLid ? "Keep this Mac awake with the lid closed?" : "Keep this Mac and display awake?"
    }

    var action: String { switching ? "Switch Mode" : "Start Timer" }

    var message: String {
        if !request.closedLid {
            return "Prevent idle sleep for \(request.duration.label). This uses extra battery. Closing the lid can still put your Mac to sleep."
        }
        let span = switching ? "the remaining timer (\(StayAwakeDuration.countdown(request.seconds)))" : request.duration.label
        return "With administrator approval, sleep is disabled on the whole Mac for \(span). This may block manual Sleep and uses extra battery. Lid behavior varies. Keep your Mac ventilated and out of bags. If interrupted, the setting can persist across restarts. Choose Open lid to restore sleep."
    }
}

struct StayAwakeBadge: View {
    let session: StayAwakeSession
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            Text("!").font(.astra(size: 12, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 16, height: 16)
                .background(Color(red: 0.85, green: 0.15, blue: 0.19), in: Circle())
                .frame(width: 22, height: 24).contentShape(Rectangle())
        }
        .astraButtonStyle(.plain)
        .help("Review the sleep setting for this Mac")
        .accessibilityLabel("Stay Awake needs attention. Review the sleep setting")
        .accessibilityIdentifier("awake.recovery")
        .astraPopover(isPresented: $showing) {
            StayAwakeRecovery(session: session)
                .font(.astra(.body))
                .padding(16).frame(width: 302)
        }
    }
}

struct StayAwakeRecovery: View {
    let session: StayAwakeSession
    var compact = false

    var body: some View {
        let restore = session.transition == .uncertain
        VStack(alignment: .leading, spacing: compact ? 4 : 8) {
            if session.duration != nil && session.transition != nil {
                StayAwakeTimerBar(session: session)
            }
            if compact && restore {
                Text("Sleep may be blocked. Restoring sleep on this Mac may override other apps.")
                    .font(.astra(size: 12)).fixedSize(horizontal: false, vertical: true)
            } else {
                if !compact { Text(restore ? "Restore sleep" : "Stop Stay Awake").font(.astra(.headline)) }
                Text(session.cleanupMessage ?? "Multplx couldn’t confirm that sleep was restored on this Mac.")
                    .font(.astra(.callout)).fixedSize(horizontal: false, vertical: true)
                if restore {
                    Text("Open lid checks and restores sleep for the whole Mac. This can override another app’s setting.")
                        .font(.astra(.callout)).fixedSize(horizontal: false, vertical: true)
                }
            }
            if restore {
                Button { session.restore() } label: {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) { AstraIcon("lid-open"); Text("Open lid") }.fixedSize()
                        Text("Open lid")
                    }
                }
                .accessibilityLabel("Open lid and restore sleep on this Mac")
                .accessibilityIdentifier("awake.restore")
                .help("Check and restore the sleep setting for this Mac")
            } else {
                Button("Retry Stop") { session.stop() }
                    .accessibilityLabel("Retry stopping Stay Awake")
                    .help("Try releasing the timer again")
            }
        }
        .buttonStyle(AstraButtonStyle())
    }
}

/// Releasing idle assertions must never depend on authorizing a repair.
struct StayAwakeTimerBar: View {
    let session: StayAwakeSession

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let seconds = session.remaining
            let time = StayAwakeDuration.countdown(seconds)
            HStack(spacing: 3) {
                ViewThatFits(in: .horizontal) {
                    Text(time).fixedSize()
                    Text(seconds >= 60 ? "\((seconds + 59) / 60)m" : "\(seconds)s").lineLimit(1)
                }
                .font(.astra(.caption, weight: .medium).monospacedDigit())
                .accessibilityLabel("Idle timer, \(time) remaining")
                Button { session.stop() } label: {
                    AstraIcon("stop", size: 16)
                        .frame(width: 22, height: 24).contentShape(Rectangle())
                }
                .astraButtonStyle(.plain)
                .accessibilityLabel("Stop the idle timer")
                .accessibilityIdentifier("awake.stop")
                .help("Stop the idle timer")
            }
        }
    }
}
