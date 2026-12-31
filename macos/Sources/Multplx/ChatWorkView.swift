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
            return "Work details"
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
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(turn.entries) { entry in
                        WorkStep(entry: entry, connected: entry.id != turn.entries.last?.id)
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 6)
            }
        }
        .font(.astra(size: max(12, textSize - 3), weight: .medium))
        .foregroundStyle(palette?.text.color ?? Color.primary)
        .tint(palette?.text.color ?? Color.accentColor)
        .onChange(of: turn.status) { _, state in
            if state.terminal { expanded = false }
        }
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
        .astraButtonStyle(.plain)
        .focused($focused)
        .foregroundStyle(palette?.text.color ?? (focused && AstraInputMode.shared.keyboard ? AstraStyle.text : AstraStyle.muted))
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

private struct WorkStep: View {
    let entry: ChatActivityEntry
    @State private var expanded = false
    @Environment(\.chatTextSize) private var textSize
    @Environment(\.chatPalette) private var palette

    let connected: Bool

    private var action: String {
        if let action = entry.action { return action }
        switch entry.kind {
        case .agent: return "spawn"
        case .reasoning: return "reasoning"
        case .commentary: return "commentary"
        case .command: return "command"
        case .tool:
            if entry.title.contains("Command") { return "command" }
            if entry.title.contains("File change") { return "edit" }
            if entry.title.contains("File read") { return "read" }
            if entry.title.contains("Web search") { return "web" }
            if entry.title.contains("Image generation") { return "image" }
            if entry.title.contains("search") || entry.title.contains("Search") { return "search" }
            if entry.title.contains("Integration") { return "mx_call_mcp" }
            if entry.title.contains("Skill") { return "mx_read_skill" }
            return "tool"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if action == "mx_application" {
                    OrbitAvatar(index: 0, size: 17)
                } else {
                    Image(systemName: ChatWorkAction.presentation(action)?.symbol ?? "wrench")
                        .font(.system(size: 13, weight: .medium))
                }
            }
            .frame(width: 22, height: 25)
            .foregroundStyle(palette?.text.color ?? Color.secondary)
            .accessibilityHidden(true)
            content
        }
        .padding(.bottom, connected ? 12 : 0)
        .background {
            if connected {
                GeometryReader { proxy in
                    Path { path in
                        path.move(to: CGPoint(x: 11, y: 25))
                        path.addLine(to: CGPoint(x: 11, y: proxy.size.height))
                    }
                    .stroke(.primary.opacity(0.23), style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [3, 4]))
                }
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            if entry.kind == .reasoning, let summary = entry.detail {
                Text(verbatim: summary)
                    .font(.astra(size: max(12, textSize - 2)))
                    .foregroundStyle(palette?.text.color ?? Color.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(Text(verbatim: summary))
                    .accessibilityIdentifier("chat-work-summary-text")
            } else if entry.kind == .commentary, let detail = entry.detail {
                markdown(detail)
                    .padding(.vertical, 4)
            } else if entry.detail != nil || entry.output != nil || !entry.images.isEmpty {
                WorkDisclosure(expanded: $expanded, identifier: "chat-work-\(entry.kind)") { title }
                if expanded {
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
                    if !entry.images.isEmpty {
                        ChatMediaGallery(items: entry.images, style: .tool)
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
