import SwiftUI

extension AgentThreadStatus {
    var color: Color {
        switch self {
        case .needsMe: .orange
        case .working: .blue
        case .waiting: AstraStyle.muted
        case .done: .green
        }
    }

    fileprivate var icon: String {
        switch self {
        case .needsMe: "circle-alert"
        case .working: "circle-dot"
        case .waiting: "circle-dashed"
        case .done: "circle-check"
        }
    }
}

struct AgentThreadAvatar: View {
    let index: Int
    let provider: ChatHarness?
    let detail: String

    var body: some View {
        OrbitAvatar(index: index, size: 33)
            .contentShape(Rectangle())
            .overlay(alignment: .bottomTrailing) {
                if let provider {
                    ProviderMark(provider: provider, size: 12)
                        .frame(width: 16, height: 16)
                        .background(AstraStyle.rail, in: Circle())
                        .offset(x: 4, y: 4)
                        .help(detail)
                }
            }
    }
}

struct AgentThreadMark: View {
    let status: AgentThreadStatus

    var body: some View {
        AstraIcon(status.icon, size: 14).foregroundStyle(status.color)
    }
}

struct AgentThreadNavigation {
    enum Mode: String, CaseIterable {
        case tree = "Tree", status = "Status"
    }

    var mode = Mode.tree
    var collapsed = Set<AgentThreadStatus>()
    var searching = false
    var query = ""
    private(set) var revealRequest = 0

    mutating func reveal(group: AgentThreadStatus?) {
        query = ""
        searching = false
        if let group { collapsed.remove(group) }
        // Even the same thread may be offscreen or in a collapsed section.
        revealRequest &+= 1
    }

    var search: String { searching ? query.trimmingCharacters(in: .whitespacesAndNewlines) : "" }

    func matches(_ row: AgentThreads.Row) -> Bool {
        search.isEmpty || [row.recipient, row.agent.name, row.agent.id, row.roleDescription, row.node.statusLabel,
                           row.node.task?.project.displayName ?? ""].contains { $0.localizedStandardContains(search) }
    }

    // A single dynamic collection keeps the pinned root, group headings
    // and every worker in the same update path. Nested lazy groups keyed
    // only by status can retain the old recipient and its activation closure.
    enum Entry: Identifiable {
        case thread(AgentThreads.Row)
        case heading(AgentThreadStatus, Int)

        var id: String {
            switch self {
            case .thread(let row): row.id
            case .heading(let status, _): "group:" + status.rawValue
            }
        }
    }

    func entries(_ rows: [AgentThreads.Row]) -> [Entry] {
        guard mode == .status, search.isEmpty else { return rows.map(Entry.thread) }
        var entries = [Entry]()
        if let head = rows.first(where: { $0.node.isRoot }) { entries.append(.thread(head)) }
        let groups = Dictionary(grouping: rows.filter { !$0.node.isRoot }, by: \.status)
        for status in AgentThreadStatus.allCases {
            guard let group = groups[status] else { continue }
            entries.append(.heading(status, group.count))
            if !collapsed.contains(status) { entries.append(contentsOf: group.map(Entry.thread)) }
        }
        return entries
    }
}

struct AgentThreadsSidebar: View {
    let workspace: Workspace
    let scope: AgentWorkspaceScope
    let source: GraphAgentSelection
    @Binding var navigation: AgentThreadNavigation
    let select: (NativeTarget) -> Void
    let onCreate: (NativeTarget) -> Void
    let covered: Bool
    let close: () -> Void
    @FocusState private var focusedSearch: Bool
    @State private var highlighted: String?
    @State private var discard: Workspace.DiscardThreadDraft?
    @State private var failure: String?

    private var selection: String? { scope.changed ? nil : scope.node.id }

    var body: some View {
        let threads = AgentThreads(model: scope.model, state: workspace.host.snapshot)
        let results = navigation.search.isEmpty ? threads.rows : threads.rows.filter(navigation.matches)
        VStack(spacing: 0) {
            heading
            if !workspace.demo {
                NewThreadButton(workspace: workspace, selection: source, onOpen: onCreate) {
                    HStack(spacing: 8) {
                        AstraIcon("plus", size: 14)
                        Text("New Thread")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(AstraButtonStyle())
                .padding(.horizontal, 17).padding(.bottom, 10)
                .accessibilityIdentifier("agent-threads-new-thread")
            }
            if navigation.searching { search(results) }
            modes
            list(results)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(AstraStyle.rail)
        .agentPanelCovered(covered, identifier: "agent-threads")
        .astraAlert("Discard this unsent draft?", isPresented: Binding(presenting: $discard), presenting: discard) { request in
            Button("Discard draft", role: .destructive) {
                do { try workspace.discardThreadDraft(request) }
                catch { failure = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This removes the unsent message and its attachments from this Mac.")
        }
        .astraAlert("Couldn’t discard draft", isPresented: Binding(presenting: $failure), presenting: failure) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in Text(verbatim: message) }
        .onChange(of: navigation.searching) {
            if !navigation.searching {
                highlighted = nil
                focusedSearch = false
            }
        }
    }

    private var heading: some View {
        HStack(spacing: 2) {
            AstraIconButton("Hide threads", icon: "panel-left", action: close)
                .keyboardShortcut("s", modifiers: [.command, .control])
                .accessibilityIdentifier("agent-threads-close")
            Text("Threads").font(.astra(size: 15, weight: .semibold)).padding(.leading, 3)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            AstraIconButton("Search threads", icon: "search", selected: navigation.searching, help: "Search threads (⌘F)") {
                if navigation.searching { endSearch() }
                else { navigation.searching = true }
            }
            .accessibilityIdentifier("agent-threads-search")
            if !workspace.demo {
                AstraIconButton("New session", icon: "new-session", action: workspace.showNewSession)
                    .disabled(workspace.setupHomeID != nil || workspace.store.counts == nil || !workspace.host.hasLiveSnapshot)
                    .accessibilityIdentifier("agent-threads-new")
            }
        }
        .padding(.horizontal, 16).frame(height: 59)
    }

    private func endSearch() {
        navigation.query = ""
        navigation.searching = false
    }

    private func search(_ results: [AgentThreads.Row]) -> some View {
        HStack(spacing: 6) {
            AstraIcon("search", size: 13).foregroundStyle(AstraStyle.muted)
            TextField("Search threads", text: $navigation.query)
                .textFieldStyle(.plain).astraKeyboardFocus().focused($focusedSearch)
                .accessibilityIdentifier("agent-threads-query")
                // Wait for AppKit to attach the new field. Only a fresh
                // Cmd-F should request focus again while it stays mounted.
                .background {
                    WorkspaceSearchFocus(overridesAutomaticFocus: true)
                        .id(workspace.threadSearchRequest)
                        .allowsHitTesting(false)
                }
                .onChange(of: navigation.query) { highlighted = results.first?.id }
                .onKeyPress(.downArrow) { move(1, in: results) }
                .onKeyPress(.upArrow) { move(-1, in: results) }
                .onSubmit {
                    guard !navigation.search.isEmpty else { return }
                    if let row = results.first(where: { $0.id == highlighted }) ?? results.first {
                        select(row.agent.target)
                    }
                }
                .onExitCommand(perform: endSearch)
            AstraIconButton("Close search", icon: "x", size: 12, action: endSearch)
        }
        .padding(.horizontal, 8).frame(height: 34)
        .background(AstraStyle.base, in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 17).padding(.bottom, 9)
    }

    private func move(_ offset: Int, in results: [AgentThreads.Row]) -> KeyPress.Result {
        guard !navigation.search.isEmpty, !results.isEmpty else { return .handled }
        let index = results.firstIndex(where: { $0.id == highlighted }) ?? -1
        highlighted = results[max(0, min(index + offset, results.count - 1))].id
        return .handled
    }

    private var modes: some View {
        HStack(spacing: 0) {
            ForEach(AgentThreadNavigation.Mode.allCases, id: \.self) { mode in
                let active = navigation.mode == mode
                Button { navigation.mode = mode } label: {
                    HStack(spacing: 7) {
                        AstraIcon(mode == .tree ? "list-tree" : "list", size: 13)
                        Text(mode.rawValue).font(.astra(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(active ? AstraStyle.text : AstraStyle.muted)
                    .frame(maxWidth: .infinity, minHeight: 28)
                    .background(active ? AstraStyle.line : .clear, in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .astraButtonStyle(.plain)
                .accessibilityIdentifier("agent-threads-" + mode.rawValue.lowercased())
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(3).background(AstraStyle.base, in: RoundedRectangle(cornerRadius: 9))
        .padding(.horizontal, 17).padding(.bottom, 12)
    }

    private func list(_ rows: [AgentThreads.Row]) -> some View {
        let tree = navigation.mode == .tree && navigation.search.isEmpty
        let entries = navigation.entries(rows)
        let selectedGroup = rows.first { $0.id == selection && !$0.node.isRoot }?.status
        return ScrollViewReader { proxy in
            AstraScrollView(gutter: .reserved) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if navigation.search.isEmpty {
                        ForEach(workspace.host.snapshot?.threadEditors ?? []) { agent in
                            let key = PortfolioTask.key(for: agent.target)
                            if key == selection || workspace.chat.drafts.hasInput(for: agent.target) {
                                draftRow(agent, key: key).id(key)
                            }
                        }
                    }
                    if rows.isEmpty {
                        Text("No matching threads").foregroundStyle(AstraStyle.muted).padding(12)
                    } else {
                        ForEach(entries) { entry in
                            switch entry {
                            case .thread(let row): button(row, tree: tree)
                            case .heading(let status, let count): section(status, count: count)
                            }
                        }
                    }
                }
                .padding(.leading, 10).padding(.bottom, 16)
            }
            .onChange(of: selectedGroup, initial: true) {
                if let selectedGroup { navigation.collapsed.remove(selectedGroup) }
            }
            .onChange(of: selection, initial: true) {
                if let selection { proxy.scrollTo(selection) }
            }
            .task(id: navigation.revealRequest) { @MainActor in
                guard navigation.revealRequest > 0, let selection else { return }
                // The newly expanded section needs a layout pass before
                // ScrollViewReader can resolve its lazy row.
                await Task.yield()
                if !Task.isCancelled { proxy.scrollTo(selection) }
            }
            .onChange(of: highlighted) {
                if let highlighted { proxy.scrollTo(highlighted) }
            }
            .onChange(of: navigation.mode) {
                if let selectedGroup { navigation.collapsed.remove(selectedGroup) }
                if let selection { proxy.scrollTo(selection) }
            }
        }
    }

    private func draftRow(_ agent: NativeAgent, key: String) -> some View {
        let selected = selection == key
        let local = workspace.chat.drafts.drafts(for: agent.target)
        let text = local.draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = text.isEmpty ? local.draft.attachments.first?.name ?? local.draft.chatReferences.first?.name ?? agent.name
            : String(text.prefix(80))
        return HStack(spacing: 4) {
            Button { select(agent.target) } label: {
                HStack(spacing: 8) {
                    AstraIcon("pencil", size: 15).foregroundStyle(AstraStyle.muted).frame(width: 33)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: title).font(.astra(size: 12.5, weight: selected ? .semibold : .medium))
                        Text("Draft · Individual thread").font(.astra(size: 11)).foregroundStyle(AstraStyle.muted)
                    }
                    .lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .frame(height: 56).contentShape(Rectangle())
            }
            .astraButtonStyle(.plain)
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityValue("Draft · Individual thread · Worker")
            .accessibilityIdentifier("agent-thread-" + key)
            .accessibilityAddTraits(selected ? .isSelected : [])
            if local.canDiscardThread {
                AstraIconButton("Discard draft", icon: "trash", size: 13, role: .destructive) {
                    discard = .init(target: agent.target, version: local.draft.archiveVersion)
                }
                .accessibilityIdentifier("agent-discard-draft-" + key)
                .disabled(!workspace.host.hasLiveSnapshot)
            }
        }
        .padding(.horizontal, 8).astraSelection(selected)
    }

    private func section(_ status: AgentThreadStatus, count: Int) -> some View {
        let closed = navigation.collapsed.contains(status)
        return Button {
            if closed { navigation.collapsed.remove(status) }
            else { navigation.collapsed.insert(status) }
        } label: {
            HStack(spacing: 7) {
                AstraIcon(closed ? "chevron-right" : "chevron-down", size: 12)
                Text(status.rawValue)
                Text("\(count)").monospacedDigit()
            }
            .font(.astra(size: 11.5, weight: .medium)).foregroundStyle(AstraStyle.muted)
            .padding(.leading, 9).frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
            .contentShape(Rectangle())
        }
        .astraButtonStyle(.plain).padding(.top, 10)
        .accessibilityLabel(status.rawValue)
        .accessibilityIdentifier("agent-threads-group-" + String(describing: status))
        .accessibilityValue("\(count), " + (closed ? "Collapsed" : "Expanded"))
    }

    private func button(_ row: AgentThreads.Row, tree: Bool) -> some View {
        let active = row.id == selection
        let depth = tree ? min(row.depth, 3) : 0
        // Only observe inactive, already loaded shelves. Listing a session
        // must not open every archive or subscribe to the active keystrokes.
        let counts = active ? nil : workspace.chat.drafts.loadedCounts(ChatDraftKey(row.agent.target))
        let hasDraft = (counts?.count ?? 0) > 0 || counts?.heldID != nil
        let detail = [row.roleDescription, row.status.rawValue, row.node.statusLabel, row.modelDescription,
                      hasDraft ? "Draft" : nil].compactMap { $0 }.joined(separator: " · ")
        return Button { select(row.agent.target) } label: {
            HStack(spacing: 8) {
                AgentThreadAvatar(index: scope.model.orbitIndex(for: row.id), provider: row.provider,
                                  detail: row.modelDescription)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: row.node.title).font(.astra(size: 12.5, weight: active ? .semibold : .medium))
                    Text(verbatim: row.subtitle).font(.astra(size: 11)).foregroundStyle(AstraStyle.muted)
                }
                .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                if hasDraft { AstraIcon("pencil", size: 12).foregroundStyle(AstraStyle.muted) }
                AgentThreadMark(status: row.status)
            }
            .padding(.horizontal, 8).frame(height: 56).contentShape(Rectangle())
        }
        .astraButtonStyle(.plain)
        .focusable().astraKeyboardFocus()
        .onKeyPress(.return) {
            select(row.agent.target)
            return .handled
        }
        .astraSelection(active)
        .modifier(ChatReferenceDrag(chat: row.agent.chatReference?.labeled(row.node.task?.threadSuffix)) {
            select(row.agent.target)
        })
        .overlay {
            if focusedSearch, highlighted == row.id {
                RoundedRectangle(cornerRadius: 10).strokeBorder(AstraStyle.muted)
                    .allowsHitTesting(false)
            }
        }
        .padding(.leading, CGFloat(depth) * 32)
        .background {
            if depth > 0 { AgentThreadGuides(row: row, depth: depth) }
        }
        .help(row.recipient + " · " + detail)
        .accessibilityLabel(Text(verbatim: row.recipient))
        .accessibilityValue(Text(verbatim: detail))
        .accessibilityIdentifier("agent-thread-" + row.id)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

private struct AgentThreadGuides: View {
    let row: AgentThreads.Row
    let depth: Int
    @Environment(\.displayScale) private var scale

    var body: some View {
        Path { path in
            let x = CGFloat(depth - 1) * 32 + 24
            for level in row.continuing where level < depth - 1 {
                let guide = CGFloat(level) * 32 + 24
                path.move(to: CGPoint(x: guide, y: 0))
                path.addLine(to: CGPoint(x: guide, y: 56))
            }
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x, y: 20))
            path.addQuadCurve(to: CGPoint(x: x + 8, y: 28), control: CGPoint(x: x, y: 28))
            if !row.isLast {
                path.move(to: CGPoint(x: x, y: 20))
                path.addLine(to: CGPoint(x: x, y: 56))
            }
        }
        .stroke(AstraStyle.muted.opacity(0.45), lineWidth: max(1 / scale, 0.8))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
