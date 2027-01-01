import SwiftUI
import UniformTypeIdentifiers

extension ChatReference {
    func displayed(in snapshot: PortfolioSnapshot?) -> Self {
        guard currentSession, let snapshot else { return self }
        let task = snapshot.tasks.first { $0.nativeAgent?.chatReference?.id == id }
        return labeled(task?.threadSuffix)
    }

    var title: String {
        if role == "orchestrator" { return sessionTitle }
        return threadSuffix.map { name + " · " + $0 } ?? name
    }

    // Session titles often come from the same prompt as the agent name.
    // Keep the original labels for display and compare only normalized text.
    private var sameTitle: Bool {
        Self.normalized(name) == Self.normalized(sessionTitle)
    }

    private static func normalized(_ label: String) -> String {
        label.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    /// Work only from the already visible titles. Full labels and context
    /// stay on the accessibility, help and removal controls.
    static func chipTitles(_ chats: [Self], width: CGFloat, font: NSFont) -> [String] {
        let titles = chats.map(\.title)
        guard titles.count > 1 else { return titles }
        let words = titles.map { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
        let keys = words.map { Set($0.map(normalized)) }
        func fits(_ text: String) -> Bool {
            (text as NSString).size(withAttributes: [.font: font]).width <= width
        }
        return titles.indices.map { index in
            let title = titles[index]
            if let suffix = chats[index].threadSuffix, !fits(title) { return suffix }
            let others = titles.indices.filter { $0 != index }
            if fits(title), !others.contains(where: { normalized(titles[$0]) == normalized(title) }) {
                return title
            }
            if let word = words[index].first(where: { word in
                !others.contains(where: { keys[$0].contains(normalized(word)) })
            }), fits(word) {
                return word
            }
            // Identical or very long names still need a visible distinction.
            return "\(index + 1) · \(title)"
        }
    }

    var subtitle: String? {
        guard sameTitle else { return role == "orchestrator" ? name : sessionTitle }
        let label = switch role {
        case "orchestrator": "Head orchestrator"
        case "coordinator", "sub-orchestrator": "Sub-orchestrator"
        default: role.capitalized
        }
        return Self.normalized(label) == Self.normalized(name) ? nil : label
    }

    var day: String? {
        guard !currentSession, updatedAtMs > 0, updatedAtMs < 253_402_300_800_000 else { return nil }
        return Date(timeIntervalSince1970: Double(updatedAtMs) / 1000).formatted(.dateTime.month(.abbreviated).day())
    }

    var context: String {
        let source = currentSession ? "Current" : "Earlier"
        var parts = [source]
        if let subtitle { parts.append(subtitle) }
        parts.append(state.capitalized)
        if !currentSession, updatedAtMs > 0, updatedAtMs < 253_402_300_800_000 {
            let date = Date(timeIntervalSince1970: Double(updatedAtMs) / 1000)
            parts.append(date.formatted(date: .abbreviated, time: .shortened))
        }
        return parts.joined(separator: " · ")
    }

    var choice: ComposerChoice {
        ComposerChoice(id: "chat:" + id, name: title, summary: context, source: "Chat",
                       skill: false, assigned: false, invocation: .chat(self), path: nil, reason: nil)
    }

    var help: String {
        "\(title)\n\(context)\nThis agent can read the referenced chat on demand, including later messages."
    }
}

extension ComposerChoice {
    var chat: ChatReference? {
        guard case .chat(let reference) = invocation else { return nil }
        return reference
    }
}

struct ChatReferenceAvatar: View {
    let chat: ChatReference
    let size: CGFloat
    @Environment(Workspace.self) private var workspace: Workspace?

    private var orbit: Int? {
        if chat.role == "orchestrator" { return 0 }
        guard chat.currentSession, let snapshot = workspace?.store.snapshot,
              let task = snapshot.tasks.first(where: { $0.nativeAgent?.chatReference?.id == chat.id })
        else { return nil }
        return snapshot.orbitIndices?[task.id]
    }

    var body: some View {
        if let orbit, orbit >= 0 { OrbitAvatar(index: orbit, size: size) }
        else { AstraAvatar(role: chat.role, id: chat.id, size: size) }
    }
}

struct ChatReferenceEntry: View {
    let chat: ChatReference
    let selected, highlighted: Bool
    let choose: () -> Void

    @ViewBuilder private var status: some View {
        let day = chat.day
        if let day {
            Text(verbatim: day).font(.astra(size: 11)).foregroundStyle(.secondary)
        }
        if selected {
            AstraIcon("check", size: 14)
        } else if day == nil {
            switch chat.state {
            case "completed": AstraIcon("circle-check", size: 13).foregroundStyle(.green)
            case "blocked", "waiting", "failed": AstraIcon("circle-alert", size: 13).foregroundStyle(.orange)
            default:
                Circle().strokeBorder(lineWidth: 1).frame(width: 13, height: 13)
                    .overlay { if ["busy", "starting"].contains(chat.state) { Circle().frame(width: 5, height: 5) } }
                    .foregroundStyle(chat.currentSession ? Color.blue : Color.secondary)
            }
        }
    }

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 8) {
                ChatReferenceAvatar(chat: chat, size: 29)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: chat.title).font(.astra(size: 12, weight: .semibold))
                        .truncationMode(chat.threadSuffix == nil ? .tail : .middle)
                    if let subtitle = chat.subtitle {
                        Text(verbatim: subtitle).font(.astra(size: 11)).foregroundStyle(.secondary)
                    }
                }.lineLimit(1)
                Spacer(minLength: 0)
                status.fixedSize()
            }
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity, minHeight: ComposerSuggestions.rowHeight)
            .background(highlighted ? AstraStyle.selection : .clear, in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .astraButtonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "\(chat.title), Chat, \(chat.context)" + (selected ? ", Attached" : "")))
        .accessibilityHint("Attach this chat for on-demand reading, including later messages.")
        .accessibilityAddTraits(highlighted ? .isSelected : [])
        .accessibilityIdentifier("composer-chat-" + chat.title)
        .help(chat.help)
    }
}

struct ChatReferenceChip: View {
    let chat: ChatReference
    let title: String

    var body: some View {
        HStack(spacing: 5) {
            ChatReferenceAvatar(chat: chat, size: 20)
            Text(verbatim: title)
                .lineLimit(1).truncationMode(chat.threadSuffix == nil ? .tail : .middle)
                .frame(maxWidth: 150, alignment: .leading)
                .accessibilityLabel("Referenced chat \(chat.title), \(chat.context)")
                .accessibilityIdentifier("chat-reference")
            if let day = chat.day {
                Text(verbatim: day).font(.astra(size: 11)).foregroundStyle(.secondary).fixedSize()
            }
        }
        .font(.astra(size: 11, weight: .medium))
        .padding(.horizontal, 9)
        .frame(height: 25)
        .foregroundStyle(AstraStyle.text)
        .background(AstraStyle.rail, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AstraStyle.line).allowsHitTesting(false))
        .help(chat.help)
    }
}

/// This type has no plain-text representation. A drop must match both the
/// current app projection and the exact address of a still-shareable row.
struct ChatReferenceDrop: Codable, Transferable {
    let id: String

    static let type = UTType(exportedAs: "app.multplx.chat-reference", conformingTo: .data)
    static let pasteboardType = NSPasteboard.PasteboardType(type.identifier)

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: type)
            .visibility(.ownProcess)
    }

    @MainActor static func read(from board: NSPasteboard, local: Bool) -> Self? {
        guard local, board.pasteboardItems?.count == 1, let data = board.data(forType: pasteboardType) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    @MainActor func resolve(host: NativeHostStore?, recipient: NativeAgent?) -> ChatReference? {
        guard let host, host.hasLiveSnapshot, let state = host.snapshot, !state.readOnly, let recipient,
              state.composerRecipients.contains(where: {
                  $0.target == recipient.target && !$0.archived && $0.reportingBlocker == nil
              }),
              let source = state.agents.first(where: { $0.chatReference?.id == id }),
              source.id != recipient.id, let chat = source.chatReference, chat.currentSession, chat.valid
        else { return nil }
        return chat.labeled(state.chatReferenceSuffixes[chat.id])
    }
}

/// A button tracks the pointer before a drag inside its label can start.
/// Give the avatar its own gesture surface outside the button. The row stays
/// the single keyboard and accessibility target.
struct ChatReferenceDrag: ViewModifier {
    let chat: ChatReference?
    let select: () -> Void

    @ViewBuilder func body(content: Content) -> some View {
        if let chat {
            content.overlay(alignment: .leading) {
                Color.clear.aspectRatio(1, contentMode: .fit)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: select)
                    .draggable(ChatReferenceDrop(id: chat.id)) {
                        ChatReferenceChip(chat: chat, title: chat.title)
                    }
                    .help("Drag to another chat’s composer to reference \(chat.title)")
                    .accessibilityHidden(true)
            }
        } else {
            content
        }
    }
}

private struct PresentsChatReferences: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var presentsChatReferences: Bool {
        get { self[PresentsChatReferences.self] }
        set { self[PresentsChatReferences.self] = newValue }
    }
}

struct ChatReferenceAnchor: PreferenceKey {
    struct Item {
        let bounds: Anchor<CGRect>
        let menu: ComposerSuggestions
    }

    static var defaultValue: Item? { nil }
    static func reduce(value: inout Item?, nextValue: () -> Item?) {
        if let item = nextValue() { value = item }
    }
}

extension View {
    /// Place the picker outside the measured draft and the bounded Home
    /// scroller so filtering never moves the editor or clips the first hit.
    func chatReferenceSurface() -> some View {
        environment(\.presentsChatReferences, true)
            .overlayPreferenceValue(ChatReferenceAnchor.self) { item in
                if let item {
                    GeometryReader { proxy in
                        let row = proxy[item.bounds]
                        if row.intersects(CGRect(origin: .zero, size: proxy.size)) {
                            // Home's surface is only as tall as its bottom dock.
                            // Convert the space above it back to logical points at the current zoom.
                            let global = proxy.frame(in: .global)
                            let above = item.menu.compact && global.width > 0
                                ? max(0, global.minY * proxy.size.width / global.width) : 0
                            let bottom = row.minY - 8
                            let height = max(0, above + bottom)
                            item.menu
                                // Home's dock precedes the shared browser and graph.
                                // Only the visible picker should precede the dock.
                                .accessibilitySortPriority(item.menu.compact ? 2 : 0)
                                .padding(6)
                                .background(AstraStyle.card, in: RoundedRectangle(cornerRadius: 15))
                                .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(AstraStyle.line))
                                .shadow(color: .black.opacity(0.22), radius: 12, y: 5)
                                .frame(width: min(438, row.width), height: height, alignment: .bottomLeading)
                                .offset(x: row.minX, y: bottom - height)
                        }
                    }
                }
            }
    }
}
