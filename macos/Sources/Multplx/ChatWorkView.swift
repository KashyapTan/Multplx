import SwiftUI

enum ChatWorkLabel {
    static func duration(_ milliseconds: Int?) -> String? {
        guard let milliseconds, milliseconds >= 0 else { return nil }
        let seconds = milliseconds / 1_000
        switch seconds {
        case 0: return "<1s"
        case 1..<60: return "\(seconds)s"
        case 60..<3600: return seconds.isMultiple(of: 60) ? "\(seconds / 60)m" : "\(seconds / 60)m \(seconds % 60)s"
        default:
            let minutes = seconds / 60 % 60
            return "\(seconds / 3600)h" + (minutes == 0 ? "" : " \(minutes)m")
        }
    }

    static func summary(_ turn: ChatTurnActivity, now: Date) -> String {
        let elapsed = duration(turn.durationMs)
        switch turn.status {
        case .running:
            if let start = turn.startedAt, let ms = Int(exactly: (now.timeIntervalSince(start) * 1_000).rounded(.down)),
               let time = duration(ms) {
                return "Working · \(time)"
            }
            return "Working…"
        case .failed: return elapsed.map { "Failed after \($0)" } ?? "Work failed"
        case .interrupted: return elapsed.map { "Interrupted after \($0)" } ?? "Interrupted"
        case .completed, .unknown:
            if let elapsed { return "Worked for \(elapsed)" }
            return turn.entries.count == 1 ? "1 step" : "\(turn.entries.count) steps"
        }
    }
}

struct ChatWorkView: View {
    let turn: ChatTurnActivity
    @Environment(\.chatTextSize) private var textSize
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 12) {
                if turn.entries.isEmpty {
                    summary
                } else {
                    WorkDisclosure(expanded: $expanded, identifier: "chat-work") { summary }
                }
                Rectangle().fill(.primary.opacity(0.10)).frame(height: 1).accessibilityHidden(true)
            }
            if expanded {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(turn.entries) { entry in
                        WorkStep(entry: entry)
                    }
                }
                .padding(.leading, 15)
                .overlay(alignment: .leading) { Rectangle().fill(.primary.opacity(0.12)).frame(width: 1).padding(.leading, 4) }
                .padding(.bottom, 6)
            }
        }
        .font(.system(size: max(12, textSize - 2)))
    }

    @ViewBuilder private var summary: some View {
        if turn.status == .running, turn.startedAt != nil {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                label(now: context.date)
            }
        } else {
            label(now: .now)
        }
    }

    private func label(now: Date) -> some View {
        HStack(spacing: 6) {
            if turn.status == .running {
                ProgressView().controlSize(.mini)
            } else if turn.status == .failed || turn.status == .interrupted {
                Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
            }
            Text(verbatim: ChatWorkLabel.summary(turn, now: now))
                .monospacedDigit()
            if turn.status != .failed && turn.entries.contains(where: { $0.status == .failed }) {
                Label("Step failed", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
            }
        }
    }
}

private struct WorkDisclosure<Label: View>: View {
    @Binding var expanded: Bool
    let identifier: String
    @ViewBuilder let label: () -> Label
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        Button {
            expanded.toggle()
        } label: {
            HStack(spacing: 7) {
                label()
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 12)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 25)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onHover { hovering = $0 }
        .foregroundStyle(hovering || focused ? Color.primary : Color.secondary)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        .accessibilityIdentifier(identifier)
        .help(expanded ? "Hide details" : "Show details")
    }
}

private struct WorkStep: View {
    let entry: ChatActivityEntry
    @State private var expanded = false
    @Environment(\.chatTextSize) private var textSize

    private var symbol: String {
        switch entry.kind {
        case .agent: "person.2"
        case .reasoning: "lightbulb"
        case .commentary: "text.bubble"
        case .command: "terminal"
        case .tool: "wrench.and.screwdriver"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if entry.kind == .commentary, let detail = entry.detail {
                ChatMarkdown(source: detail, size: max(12, textSize - 2))
                    .padding(.vertical, 4)
            } else if entry.detail != nil || entry.output != nil {
                WorkDisclosure(expanded: $expanded, identifier: "chat-work-\(entry.kind)") { title }
                if expanded {
                    if entry.kind == .reasoning, let detail = entry.detail {
                        ChatMarkdown(source: detail, size: max(12, textSize - 2))
                            .padding(.leading, 24)
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            if let detail = entry.detail {
                                Text(verbatim: detail)
                            }
                            if let output = entry.output {
                                if entry.detail != nil { Divider() }
                                Text(verbatim: output).foregroundStyle(.secondary)
                            }
                        }
                        .font(.system(size: max(12, textSize - 3), design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7))
                        .padding(.leading, 24)
                    }
                }
            } else {
                title.foregroundStyle(.secondary)
            }
        }
    }

    private var stepLabel: String {
        switch entry.kind {
        case .command: return "Command"
        case .reasoning: return "Reasoning summary"
        case .agent:
            switch entry.title.lowercased() {
            case "spawn_agent", "spawnagent", "task", "agent", "subagent": return "Spawn agent"
            case "send_message": return "Message agent"
            case "wait_agent": return "Wait for agent"
            default: return entry.title
            }
        default: return entry.title
        }
    }

    private var title: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).frame(width: 17).accessibilityHidden(true)
            Text(verbatim: stepLabel).fontWeight(.medium).lineLimit(1)
            if entry.kind != .reasoning, let preview = entry.detail?.split(separator: "\n").first {
                Text(verbatim: String(preview))
                    .font(.system(size: max(12, textSize - 3), design: entry.kind == .command ? .monospaced : .default))
                    .lineLimit(1).truncationMode(.middle)
                    .layoutPriority(-1)
            }
            switch entry.status {
            case .running: ProgressView().controlSize(.mini)
            case .failed: Text("Failed").foregroundStyle(.orange)
            case .interrupted: Text("Interrupted")
            default: EmptyView()
            }
            if let duration = ChatWorkLabel.duration(entry.durationMs) {
                Text(verbatim: duration).monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }
}
