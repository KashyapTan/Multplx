import SwiftUI

extension ChatTurnActivity {
    /// Provider status can arrive before the first item or after an answer delta.
    /// Keep one label per active turn, including turns with no public work items.
    static func display(_ messages: [ChatMessage], active: Bool, waiting: Bool,
                        turnID: String?, startedAt: Date?) -> [ChatMessage] {
        var result = messages
        let current = turnID ?? messages.last(where: { $0.activity?.status == .running })?.activity?.id
        var found = false
        for index in messages.indices {
            guard var work = messages[index].activity, !work.status.terminal else { continue }
            if active && work.id == current {
                found = true
                work.status = .running
                work.startedAt = work.startedAt ?? startedAt
                if waiting { work.finish(.waiting, at: nil) }
            } else if work.status == .running {
                // A reconnect or idle notification alone supplies no final duration.
                work.finish(.unknown, at: nil)
            } else { continue }
            result[index].activity = work
        }
        guard active, !found, !waiting else { return result }
        let work = Self.begin(current ?? "pending", at: startedAt)
        if let current, let index = result.lastIndex(where: { $0.turnID == current && $0.role == .assistant }) {
            if result[index].activity == nil { result[index].activity = work }
        } else {
            result.append(work.row)
        }
        return result
    }
}

private struct WorkProgress: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion { AstraIcon("clock-3", size: 14) }
            else { ProgressView().controlSize(.mini) }
        }
        .accessibilityHidden(true)
    }
}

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
        case .waiting: return "Waiting for your input"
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
    @Environment(\.chatPalette) private var palette
    @State var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 12) {
                if turn.entries.isEmpty {
                    summary
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("chat-work-status")
                } else {
                    WorkDisclosure(expanded: $expanded, identifier: "chat-work") { summary }
                }
            }
            if expanded {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(ChatWorkRun.group(turn.entries)) { run in
                        WorkRunView(run: run)
                    }
                }
                .padding(.leading, 25)
                .overlay(alignment: .leading) { Rectangle().fill(.primary.opacity(0.12)).frame(width: 1).padding(.leading, 7) }
                .padding(.bottom, 6)
            }
        }
        .font(.astra(size: max(12, textSize - 3), weight: .medium))
        .foregroundStyle(palette?.text.color ?? Color.primary)
        .tint(palette?.text.color ?? Color.accentColor)
        .preference(key: ChatRowInteraction.self, value: expanded)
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
                WorkProgress()
            } else if turn.status == .failed || turn.status == .interrupted {
                AstraIcon("circle-alert").foregroundStyle(.orange)
            } else {
                AstraIcon("clock-3", size: 14)
            }
            Text(verbatim: ChatWorkLabel.summary(turn, now: now))
                .monospacedDigit()
        }
    }
}

private struct WorkDisclosure<Label: View>: View {
    @Binding var expanded: Bool
    let identifier: String
    @ViewBuilder let label: () -> Label
    @Environment(\.chatPalette) private var palette
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        Button {
            expanded.toggle()
        } label: {
            HStack(spacing: 7) {
                label()
                AstraIcon(expanded ? "chevron-down" : "chevron-right", size: 13)
            }
            .frame(minHeight: 25)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onHover { hovering = $0 }
        .foregroundStyle(palette?.text.color ?? (hovering || focused ? AstraStyle.text : AstraStyle.muted))
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        .accessibilityIdentifier(identifier)
        .help(expanded ? "Hide details" : "Show details")
    }
}

/// Group adjacent tools without crossing an update, a summary or an agent action.
struct ChatWorkRun: Identifiable {
    let id: String
    var entries: [ChatActivityEntry]

    static func group(_ entries: [ChatActivityEntry]) -> [Self] {
        var runs = [Self]()
        for entry in entries {
            if let previous = runs.last?.entries.last,
               [ChatActivityEntry.Kind.command, .tool].contains(previous.kind),
               [ChatActivityEntry.Kind.command, .tool].contains(entry.kind) {
                runs[runs.count - 1].entries.append(entry)
            } else {
                runs.append(Self(id: entry.id, entries: [entry]))
            }
        }
        return runs
    }

    var summary: String {
        let commands = entries.filter { $0.kind == .command }.count
        let tools = entries.count - commands
        return [commands > 0 ? "\(commands) command" + (commands == 1 ? "" : "s") : nil,
                tools > 0 ? "\(tools) tool call" + (tools == 1 ? "" : "s") : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

private struct WorkRunView: View {
    let run: ChatWorkRun
    @State private var expanded: Bool

    init(run: ChatWorkRun) {
        self.run = run
        // Keep an already visible step in place if the stream appends a sibling.
        _expanded = State(initialValue: run.entries.count == 1)
    }

    var body: some View {
        let grouped = run.entries.count > 1
        if grouped {
            WorkDisclosure(expanded: $expanded, identifier: "chat-work-tools") {
                AstraIcon("files")
                Text(verbatim: run.summary)
                if run.entries.contains(where: { $0.status == .failed }) {
                    AstraIcon("circle-alert").foregroundStyle(.orange)
                } else if run.entries.contains(where: { $0.status == .running }) {
                    WorkProgress()
                }
            }
        }
        if !grouped || expanded {
            ForEach(run.entries) { entry in
                WorkStep(entry: entry).padding(.leading, grouped ? 22 : 0)
            }
        }
    }
}

private struct WorkStep: View {
    let entry: ChatActivityEntry
    @State private var expanded = false
    @Environment(\.chatTextSize) private var textSize
    @Environment(\.chatPalette) private var palette

    private var symbol: String {
        switch entry.kind {
        case .agent: "coding-agent"
        case .reasoning: "circle-info"
        case .commentary: "message-square"
        case .command: "terminal"
        case .tool: "files"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if entry.kind == .commentary, let detail = entry.detail {
                markdown(detail)
                    .padding(.vertical, 4)
            } else if entry.detail != nil || entry.output != nil || !entry.images.isEmpty {
                WorkDisclosure(expanded: $expanded, identifier: "chat-work-\(entry.kind)") { title }
                if expanded {
                    if entry.kind == .reasoning, let detail = entry.detail {
                        markdown(detail)
                            .padding(.leading, 24)
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            if let detail = entry.detail {
                                Text(verbatim: detail)
                                    .font(ChatCodeStyle.font(for: detail, size: max(12, textSize - 3)))
                            }
                            if let output = entry.output {
                                if entry.detail != nil { Divider() }
                                Text(verbatim: output)
                                    .font(ChatCodeStyle.font(for: output, size: max(12, textSize - 3)))
                                    .foregroundStyle(palette?.text.color ?? Color.secondary)
                            }
                        }
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(palette?.bubble.color ?? Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7))
                        .padding(.leading, 24)
                    }
                    if !entry.images.isEmpty {
                        ChatMediaGallery(items: entry.images, style: .tool)
                            .padding(.leading, 24)
                    }
                }
            } else {
                title.foregroundStyle(palette?.text.color ?? Color.secondary)
            }
        }
    }

    private func markdown(_ detail: String) -> some View {
        let blocks = ChatMarkdownBlock.parse(detail)
        let links = ChatFileLinks.Reading(blocks: blocks).actions
        return ChatMarkdown(source: detail, size: max(12, textSize - 2), palette: palette, preparedBlocks: blocks)
            .overlay(alignment: .bottomLeading) {
                if !links.isEmpty {
                    FilePreviewLinkActions(actions: links, identifier: "chat-work-file-link")
                }
            }
    }

    private var stepLabel: String {
        switch entry.kind {
        case .command: return entry.title.hasPrefix("Command · exit") ? entry.title : "Command"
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
            AstraIcon(symbol, size: 16)
            Text(verbatim: stepLabel).lineLimit(1)
            if entry.kind != .reasoning, let preview = entry.detail?.split(separator: "\n").first {
                Text(verbatim: String(preview))
                    .font(.astra(size: max(12, textSize - 3)))
                    .lineLimit(1).truncationMode(.middle)
                    .layoutPriority(-1)
            }
            if !entry.images.isEmpty {
                AstraIcon("image", size: 14)
                Text(verbatim: String(entry.images.count))
                    .accessibilityLabel(entry.images.count == 1 ? "1 image" : "\(entry.images.count) images")
            }
            switch entry.status {
            case .running: WorkProgress()
            case .failed: Text("Failed").foregroundStyle(.orange)
            case .interrupted: Text("Interrupted")
            default: EmptyView()
            }
            if let duration = ChatWorkLabel.duration(entry.durationMs) {
                Text(verbatim: duration).monospacedDigit().foregroundStyle(palette?.text.color ?? Color.secondary)
            }
        }
    }
}
