import SwiftUI

/// Load on demand. A presentation owns one snapshot, even as the user types,
/// and switching attempts invalidates both the snapshot and pending replies.
@MainActor @Observable final class ComposerTools {
    enum Tab: String, CaseIterable { case all = "All", skills = "Skills", tools = "Tools", history = "History" }

    var presented = false
    var token: ComposerToken?
    var tab: Tab = .all
    var query = ""
    var highlight = 0
    private(set) var loading = false
    private(set) var warning: String?
    private(set) var target: NativeTarget?
    private(set) var choices = [ComposerChoice]()
    private(set) var recent = [String]()
    var refresh = UUID()

    var open: Bool { presented || token != nil }

    func show() {
        token = nil
        tab = .all
        query = ""
        highlight = 0
        presented = true
    }

    func update(_ next: ComposerToken?) {
        guard !presented, next != token else { return }
        token = next
        highlight = 0
    }

    func load(host: NativeHostStore?, agent: NativeAgent?) async {
        target = nil
        choices = []
        recent = []
        warning = nil
        loading = false
        guard open else { return }
        guard let host, let agent, let current = ExtensionSettings.current(host) else {
            warning = "Reconnect to load skills and tools."
            return
        }
        loading = true
        let catalog = try? await LibraryCatalog.read(host: host, target: current, projectID: agent.projectID)
        guard !Task.isCancelled else { return }
        let legacy: SkillCatalog? = try? await ExtensionSettings.read(.skills, host: host, target: current)
        guard !Task.isCancelled else { return }
        loading = false
        guard ExtensionSettings.current(host) == current,
              host.snapshot?.agents.contains(where: { $0.target == agent.target && $0.provider == agent.provider }) == true
        else {
            warning = "This chat changed. Refresh to check access."
            return
        }
        if catalog == nil || legacy == nil || catalog?.warnings.isEmpty == false || legacy?.warnings.isEmpty == false {
            warning = "Some items couldn’t load. Check Tools in Settings."
        }
        target = agent.target
        choices = ComposerChoice.choices(catalog?.items ?? [], legacy: legacy?.skills ?? [], for: agent)
        recent = ComposerChoice.recent(choices, messages: agent.messages)
    }

    var results: [ComposerChoice] {
        let term = token?.query ?? query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = choices.filter { choice in
            if token == nil && (tab == .skills && !choice.skill || tab == .tools && choice.skill) { return false }
            return choice.matches(term)
        }
        func rank(_ item: ComposerChoice) -> Int {
            if !item.enabled { return 20 }
            if !term.isEmpty {
                if item.name.localizedCaseInsensitiveCompare(term) == .orderedSame { return 0 }
                if item.name.lowercased().hasPrefix(term.lowercased()) { return 1 }
            }
            return 2 + (recent.firstIndex(of: item.id) ?? 5)
        }
        return filtered.sorted { lhs, rhs in
            let a = rank(lhs), b = rank(rhs)
            return a == b ? lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending : a < b
        }
    }

    func advance(_ amount: Int) {
        let count = results.prefix(while: \.enabled).count
        guard count > 0 else { return }
        highlight = (highlight + count + amount) % count
    }

    func accept(_ select: (ComposerChoice) -> Void) {
        let list = results
        if list.indices.contains(highlight), list[highlight].enabled { select(list[highlight]) }
    }

    func handle(_ selector: Selector, select: (ComposerChoice) -> Void) -> Bool {
        guard token != nil else { return false }
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)): update(nil)
        case #selector(NSResponder.moveDown(_:)): advance(1)
        case #selector(NSResponder.moveUp(_:)): advance(-1)
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)):
            if let event = NSApplication.shared.currentEvent, event.type == .keyDown {
                guard event.modifierFlags.intersection([.shift, .option, .command, .control]).isEmpty else { return false }
                if event.isARepeat { return true }
            }
            accept(select)
        default: return false
        }
        return true
    }
}

struct ComposerToolBrowser: View {
    @Bindable var tools: ComposerTools
    let agent: NativeAgent
    let draft: MessageDraft
    let select: (ComposerChoice) -> Void
    @FocusState private var searching: Bool

    private var guidance: String {
        switch agent.provider {
        case "codex": "Use $name for a native skill. Codex may also load skills automatically."
        case "claude": "Assign Claude skills in Tools before requesting /name. The agent may also choose an assigned skill."
        case "cursor": "Cursor receives /name as text. Unverified commands depend on the current session."
        default: "Choosing a tool edits the draft. The agent may also discover skills automatically."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Skills and tools").font(.headline)
                Spacer()
                Text(LibraryAudience.label(agent.provider)).foregroundStyle(.secondary)
                AstraIconButton("Refresh skills and tools", icon: "refresh") { tools.refresh = UUID() }
                    .disabled(tools.loading)
                AstraIconButton("Close skills and tools", icon: "x") { tools.presented = false }
            }
            HStack(spacing: 6) {
                ForEach(ComposerTools.Tab.allCases, id: \.self) { section in
                    Button(section.rawValue) { tools.tab = section }
                        .buttonStyle(AstraButtonStyle(primary: tools.tab == section))
                        .accessibilityIdentifier("composer-tool-" + section.rawValue.lowercased())
                        .accessibilityAddTraits(tools.tab == section ? .isSelected : [])
                }
            }
            Text(verbatim: agent.id == "main" ? "For main chat" : "For " + agent.name + " · " + LibraryAudience.label(agent.role))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            if tools.tab == .history {
                ComposerToolHistory(agent: agent)
            } else {
                TextField("Search names, sources and descriptions", text: $tools.query)
                    .textFieldStyle(.roundedBorder)
                    .focused($searching)
                    .accessibilityIdentifier("composer-tool-search")
                    .onSubmit { tools.accept(select) }
                    .onMoveCommand { direction in
                        if direction == .up || direction == .down { tools.advance(direction == .down ? 1 : -1) }
                    }
                ComposerSuggestions(tools: tools, draft: draft, inline: false, select: select)
                Spacer(minLength: 0)
                Text(verbatim: "Type / or @ to search. " + guidance + " Providers can load items outside these suggestions.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { searching = true }
        .onChange(of: tools.query) { _, _ in tools.highlight = 0 }
        .onChange(of: tools.tab) { _, _ in tools.highlight = 0; searching = true }
        .onExitCommand { tools.presented = false }
        .padding(14)
        .frame(width: 404, height: 434, alignment: .topLeading)
    }
}

struct ComposerSuggestions: View {
    let tools: ComposerTools
    let draft: MessageDraft
    let inline: Bool
    let select: (ComposerChoice) -> Void

    var body: some View {
        let rows = tools.results
        VStack(alignment: .leading, spacing: 5) {
            if tools.loading {
                HStack { ProgressView().controlSize(.small); Text("Loading skills and tools…") }
            } else {
                if let warning = tools.warning {
                    Text(warning).font(.caption).foregroundStyle(.orange)
                }
                if rows.isEmpty && tools.warning == nil {
                    Text(tools.choices.isEmpty ? "Add skills or tools in Settings." : "No matching skills or tools.")
                        .foregroundStyle(.secondary)
                } else if !rows.isEmpty {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 3) {
                                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                                    entry(row, highlighted: tools.highlight == index && row.enabled)
                                        .id(index)
                                }
                            }
                        }
                        .frame(height: inline ? CGFloat(min(rows.count, 3) * 51) : nil)
                        .onChange(of: tools.highlight) { _, index in proxy.scrollTo(index) }
                        .onChange(of: rows.first?.id) { _, _ in proxy.scrollTo(0, anchor: .top) }
                    }
                }
                if inline {
                    Text("↑↓ Browse    ↩ Choose    Esc Keep typing").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer-suggestions")
    }

    private func entry(_ row: ComposerChoice, highlighted: Bool) -> some View {
        let selected = row.selected(in: draft)
        let status = row.reason ?? (selected ? "Selected" : row.invocation?.label ?? "")
        let help = [row.name, row.summary, status].joined(separator: "\n")
        return HStack(spacing: 4) {
            Button { select(row) } label: {
                HStack(spacing: 8) {
                    AstraIcon(row.skill ? "skill" : "files", size: 15)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(verbatim: row.name).fontWeight(.medium).lineLimit(1)
                            if tools.recent.contains(row.id) { Text("Recent").font(.caption2).foregroundStyle(.secondary) }
                            Spacer(minLength: 0)
                            Text(verbatim: status).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                        }
                        Text(verbatim: row.source + (row.summary.isEmpty ? "" : " · " + row.summary))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(inline ? 1 : 2)
                    }
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(highlighted ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!row.enabled)
            .accessibilityLabel("\(row.name), \(row.skill ? "Skill" : "Tool"), \(row.source), \(status)")
            .accessibilityHint(row.summary)
            .accessibilityAddTraits(highlighted ? .isSelected : [])
            .accessibilityIdentifier("composer-tool-" + row.name)
            .help(help)
            if !inline, let path = row.path, !path.isEmpty {
                WorkspacePathButton(path: path, actionLabel: "Copy source path for \(row.name)")
            }
        }
    }
}

struct ComposerToolHistory: View {
    let agent: NativeAgent

    static func active(_ agent: NativeAgent) -> String? {
        guard agent.canInterrupt, agent.target.turnID != nil else { return nil }
        for message in agent.messages.reversed() where message.role == "system" {
            guard message.id.hasPrefix(agent.target.executionID + ":tool:") else { continue }
            if message.status == "sent" && message.text == "Skill invocation" { return "Skill running" }
            if message.status == "completed", let skill = message.skillRead { return skill }
        }
        return nil
    }

    static func entries(_ agent: NativeAgent) -> [ChatActivityEntry] {
        var seen = Set<String>()
        var history = [ChatActivityEntry]()
        for message in agent.messages where seen.insert(message.id).inserted {
            if var entry = message.toolActivity(step: history.count + 1) {
                switch entry.status {
                case .interrupted: entry.title += " · Stopped"
                case .failed: entry.title += " · Failed"
                default: break
                }
                history.append(entry)
            } else if message.role == "user", let skill = message.attachments.compactMap(ChatAttachment.skillName).first {
                history.append(ChatActivityEntry(id: message.id, kind: .tool,
                    title: "\(history.count + 1). Selected · \(skill)",
                    output: "Attached to this message. Execution is unconfirmed unless the provider reports it.",
                    status: .unknown))
            }
        }
        return history.reversed()
    }

    var body: some View {
        let entries = Self.entries(agent)
        VStack(alignment: .leading, spacing: 8) {
            Text(agent.historyTruncated ? "Recent activity in this chat" : "Activity in this chat")
                .font(.subheadline.weight(.medium))
            if let active = Self.active(agent) {
                AstraLabel("This turn · " + active, icon: "skill").lineLimit(1)
            }
            if entries.isEmpty {
                Text("No recorded tool calls or skill attachments.").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(entries) { entry in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: entry.title).fontWeight(.medium)
                                    .foregroundStyle(entry.status == .failed ? Color.orange : Color.primary)
                                if let detail = entry.output {
                                    Text(verbatim: detail).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Spacer(minLength: 0)
            Text("Providers may omit skill activity. Selecting or mentioning a tool doesn’t confirm a run.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("composer-activity")
    }
}
