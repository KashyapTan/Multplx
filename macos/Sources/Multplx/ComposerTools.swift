import ScrollChrome
import SwiftUI

/// Load on demand. A presentation owns one snapshot, even as the user types,
/// and switching attempts invalidates both the snapshot and pending replies.
@MainActor @Observable final class ComposerTools {
    enum Tab: String, CaseIterable { case all = "All", skills = "Skills", tools = "Tools", history = "History" }

    var presented = false
    var token: ComposerToken? {
        didSet {
            guard token != oldValue else { return }
            chatAnchors = []
            resetChats()
            filter()
        }
    }
    private(set) var chatSearch: ChatReferencePage.Search?
    private(set) var chatAnchors = [String]()
    private(set) var nextChats: String?
    private(set) var chatWarning: String?
    private(set) var findingChats = false
    private var chatChoices = [ComposerChoice]()
    private var chatRequest = UUID()
    private var navigated = false
    private var openingToken: ComposerToken?
    var replacement: ComposerToken? { presented ? openingToken : token }
    private(set) var needsDiscovery = false
    var tab: Tab = .all { didSet { if tab != oldValue { filter() } } }
    var query = "" { didSet { if query != oldValue { filter() } } }
    var highlight = 0
    private(set) var loading = false
    private(set) var warning: String?
    private(set) var target: NativeTarget?
    private(set) var context: LibraryContext?
    private(set) var discovering = false
    static let pageSize = 32
    private var index: ComposerIndex?
    @ObservationIgnored private var matches = [Int]()
    private(set) var count = 0
    private(set) var offset = 0
    private(set) var results = [ComposerChoice]()
    var recent: [String] { index?.recent ?? [] }
    var hasChoices: Bool { index?.entries.isEmpty == false }
    var refresh: UUID?
    private var lastRefresh: UUID?
    private var attempted: LibraryContext?
    private var loadID = UUID()
    private var lastPermission: String?
    private var lastProject: String?
    private var lastProvider: String?
    private var lastRole: String?
    private(set) var discoveryStatus: String?

    // The @ button searches separately from the editor. Opening, filtering
    // and cancelling must not change its selection or draft archive.
    var chatFilter: String? {
        didSet {
            guard chatFilter != oldValue else { return }
            chatAnchors = []
            resetChats()
            filter()
        }
    }
    var showingChats: Bool { chatFilter != nil || token?.marker == "@" }
    var open: Bool { presented || token != nil || chatFilter != nil }

    func show() {
        chatFilter = nil
        openingToken = token?.chatPhrase == true ? nil : token
        query = openingToken?.query ?? ""
        token = nil
        refresh = nil
        lastRefresh = nil
        attempted = nil
        tab = .all
        highlight = 0
        presented = true
    }

    func update(_ next: ComposerToken?) {
        guard !presented else { return }
        if chatFilter != nil { chatFilter = nil }
        guard next != token else { return }
        // A space following a complete tool/tag ends the invocation when
        // we already know there are no longer matching chat names.
        if let next, next.chatPhrase, next.query.hasSuffix(" "), let token,
           next.query == token.query + " ", chatSearch?.token == token, !findingChats,
           nextChats == nil, chatAnchors.isEmpty, !chatChoices.contains(where: { $0.chat?.matches(next.query) == true }) {
            self.token = nil
            return
        }
        token = next
        highlight = 0
    }

    func load(host: NativeHostStore?, agent: NativeAgent?, draft: MessageDraft? = nil) async {
        let request = UUID()
        loadID = request
        let retain = host?.hasLiveSnapshot == true && target != nil && target == agent?.target &&
            host.map { LibraryContext($0) } == context && lastPermission == agent?.preferences?.permission &&
            lastProvider == agent?.provider && lastProject == agent?.projectID && lastRole == agent?.role
        if !retain || !open {
            target = nil
            context = nil
            index = nil
            filter()
        }
        discovering = false
        discoveryStatus = nil
        needsDiscovery = false
        warning = nil
        loading = false
        guard open, chatFilter == nil, !presented || tab != .history else { return }
        guard let host, let agent, let current = ExtensionSettings.liveTarget(host) else {
            warning = "Reconnect to load skills and tools."
            return
        }
        loading = true
        let scope = LibraryContext(host)
        func matchesRecipient() -> Bool {
            ExtensionSettings.liveTarget(host) == current && LibraryContext(host) == scope &&
                host.snapshot?.composerRecipients.contains {
                    $0.target == agent.target && $0.provider == agent.provider && $0.role == agent.role &&
                        $0.projectID == agent.projectID && $0.preferences?.permission == agent.preferences?.permission
                } == true
        }
        func ready() async -> Bool {
            let snapshot = await host.readySnapshot(for: current)
            guard !Task.isCancelled, loadID == request else { return false }
            guard snapshot != nil, matchesRecipient() else {
                loading = false
                warning = "Couldn’t verify this chat. Refresh to check access."
                return false
            }
            return true
        }
        guard await ready() else { return }
        let catalog = try? await LibraryCatalog.read(host: host, target: current, projectID: agent.projectID)
        guard !Task.isCancelled, loadID == request, await ready() else { return }
        let legacy: SkillCatalog? = try? await ExtensionSettings.read(.skills, host: host, target: current)
        guard !Task.isCancelled, loadID == request else { return }
        let selection = ComposerChoice.Selection(draft)
        let prepared = await Task.detached(priority: .userInitiated) {
            ComposerIndex(items: catalog?.items ?? [], legacy: legacy?.skills ?? [], agent: agent, selection: selection)
        }.value
        guard !Task.isCancelled, loadID == request else { return }
        loading = false
        guard matchesRecipient() else {
            warning = "This chat changed. Refresh to check access."
            return
        }
        if retain, catalog == nil || legacy == nil {
            warning = "Couldn’t refresh all tools. Showing the last list for this chat."
            return
        }
        if catalog == nil || legacy == nil || catalog?.warnings.isEmpty == false || legacy?.warnings.isEmpty == false {
            warning = "Some items couldn’t load. Check Tools in Settings."
        }
        target = agent.target
        context = scope
        lastPermission = agent.preferences?.permission
        lastProject = agent.projectID
        lastProvider = agent.provider
        lastRole = agent.role
        replace(with: prepared)
        guard let catalog else { return }
        let missing = catalog.nativeObservedAt?[agent.provider] == nil
        // Typing a path, email or shell variable should not launch a CLI.
        // Only opening the picker or explicitly refreshing can start discovery.
        guard presented else {
            needsDiscovery = missing && host.snapshot?.providers.contains(where: {
                $0.id == agent.provider && $0.state == "connected" && $0.account?.isEmpty == false
            }) == true
            return
        }
        let force = refresh != nil && refresh != lastRefresh
        guard (missing && attempted != scope) || force, await ready(), presented else { return }
        lastRefresh = refresh
        attempted = scope
        discovering = true
        let progress = Task {
            var previous = catalog.nativeRevision
            while !Task.isCancelled && discovering && loadID == request {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let state = try? await LibraryProgress.read(host: host, target: current),
                      !Task.isCancelled, loadID == request, matchesRecipient() else { continue }
                discoveryStatus = state.nativeDiscovery[agent.provider].map(LibraryProgress.label)
                guard state.nativeRevision != previous,
                      let partial = try? await LibraryCatalog.read(host: host, target: current,
                                                                  projectID: agent.projectID) else { continue }
                let prepared = await Task.detached(priority: .userInitiated) {
                    ComposerIndex(items: partial.items, legacy: legacy?.skills ?? [], agent: agent, selection: selection)
                }.value
                guard !Task.isCancelled, loadID == request, matchesRecipient() else { return }
                previous = partial.nativeRevision
                replace(with: prepared)
            }
        }
        defer { progress.cancel() }
        let refreshed = try? await catalog.discoverIfMissing(host: host, target: current, projectID: agent.projectID,
                                                             provider: agent.provider, force: force)
        progress.cancel()
        guard !Task.isCancelled, loadID == request else { return }
        discovering = false
        guard matchesRecipient() else {
            target = nil
            index = nil
            filter()
            warning = "This chat changed. Refresh to check access."
            return
        }
        guard let refreshed else {
            warning = "Couldn’t refresh provider tools. Showing the last list for this chat."
            return
        }
        if refreshed.warnings.count > catalog.warnings.count {
            warning = "Some provider tools are unavailable. Retry discovery in Tools."
        }
        guard refreshed.nativeObservedAt?[agent.provider] != nil else { return }
        let replacement = await Task.detached(priority: .userInitiated) {
            ComposerIndex(items: refreshed.items, legacy: legacy?.skills ?? [], agent: agent, selection: selection)
        }.value
        guard !Task.isCancelled, loadID == request, matchesRecipient() else { return }
        replace(with: replacement)
    }

    private func resetChats() {
        chatRequest = UUID()
        chatChoices = []
        chatSearch = nil
        nextChats = nil
        chatWarning = nil
        findingChats = false
        navigated = false
    }

    func chatPage(older: Bool) {
        if older, let nextChats { chatAnchors.append(nextChats) }
        else if !older, !chatAnchors.isEmpty { chatAnchors.removeLast() }
        else { return }
        resetChats()
        filter()
    }

    func findChats(_ search: ChatReferencePage.Search?, host: NativeHostStore?, agent: NativeAgent?,
                   debounce: Bool = true) async {
        guard !Task.isCancelled, showingChats,
              search == nil || (search?.token == token && search?.query == (token?.query ?? chatFilter)) else { return }
        // Newly verified chats can insert a row before a keyboard selection.
        // Changing the query or paging already clears the selection.
        let keep = chatSearch?.target == search?.target && navigated && results.indices.contains(highlight)
            ? results[highlight].id : nil
        resetChats()
        filter()
        guard let search, let host, let agent else {
            if token?.chatPhrase == true { update(nil); return }
            chatWarning = "Chat references are unavailable here."
            return
        }
        let request = chatRequest
        chatSearch = search
        findingChats = true
        defer { if request == chatRequest { findingChats = false } }
        do {
            if debounce && !search.query.isEmpty { try await Task.sleep(for: .milliseconds(120)) }
            guard request == chatRequest else { return }
            let page = try await ChatReferencePage.read(search, host: host, agent: agent)
            guard request == chatRequest, search.token == token else { return }
            let selected = navigated && results.indices.contains(highlight) ? results[highlight].id : keep
            let phrase = search.token?.chatPhrase == true
            let matches = phrase ? page.rows.filter { $0.matches(search.query) } : page.rows
            if phrase && matches.isEmpty && page.before == nil && chatAnchors.isEmpty {
                update(nil)
                return
            }
            chatChoices = matches.map { $0.choice }
            nextChats = page.before
            filter()
            restoreSelection(selected)
            if selected != nil { navigated = true }
        } catch {
            guard !Task.isCancelled, request == chatRequest else { return }
            if token?.chatPhrase == true { update(nil); return }
            chatWarning = "Couldn’t load chats. Type @ again to retry."
        }
    }

    private func replace(with replacement: ComposerIndex) {
        let selected = results.indices.contains(highlight) ? results[highlight].id : nil
        index = replacement
        filter()
        restoreSelection(selected)
    }

    private func restoreSelection(_ id: String?) {
        guard let id else { return }
        if let position = (0..<count).first(where: { choice(at: $0)?.id == id && choice(at: $0)?.enabled == true }) {
            move(to: position)
        }
    }

    private func choice(at position: Int) -> ComposerChoice? {
        if position < chatChoices.count { return chatChoices[position] }
        return index?.entries[matches[position - chatChoices.count]].choice
    }

    private func filter() {
        let term = token?.query ?? query.trimmingCharacters(in: .whitespacesAndNewlines)
        let skills = token == nil && (tab == .skills || tab == .tools) ? tab == .skills : nil
        matches = chatFilter != nil || token?.chatPhrase == true ? [] : index?.matches(term, skills: skills) ?? []
        count = chatChoices.count + matches.count
        offset = 0
        highlight = 0
        updatePage()
    }

    private func updatePage() {
        results = (offset..<min(count, offset + Self.pageSize)).compactMap(choice(at:))
    }

    private func move(to position: Int) {
        guard (0..<count).contains(position) else { return }
        let next = position / Self.pageSize * Self.pageSize
        if next != offset { offset = next; updatePage() }
        highlight = position - offset
    }

    func page(_ direction: Int) {
        navigated = true
        move(to: offset + Self.pageSize * direction)
    }

    func advance(_ amount: Int) {
        guard count > 0 else { return }
        navigated = true
        let position = offset + highlight
        for step in 1...count {
            let next = (position + amount * step + count) % count
            if choice(at: next)?.enabled == true { move(to: next); return }
        }
    }

    func accept(_ select: (ComposerChoice) -> Void) {
        let list = results
        if list.indices.contains(highlight), list[highlight].enabled { select(list[highlight]) }
    }

    func handle(_ selector: Selector, select: (ComposerChoice) -> Void) -> Bool {
        guard token != nil || chatFilter != nil else { return false }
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
                Text("Skills and tools").font(.astra(.headline))
                Spacer()
                HStack(spacing: 6) {
                    if let provider = ChatHarness(rawValue: agent.provider) {
                        ProviderMark(provider: provider, size: 14)
                    }
                    Text(LibraryAudience.label(agent.provider)).foregroundStyle(.secondary)
                }
                AstraIconButton("Refresh skills and tools", icon: "refresh") { tools.refresh = UUID() }
                    .disabled(tools.loading || tools.discovering || tools.tab == .history)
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
            Text(verbatim: agent.target.taskID == "main" ? "For main chat" : "For " + agent.name + " · " + LibraryAudience.label(agent.role))
                .font(.astra(.caption)).foregroundStyle(.secondary).lineLimit(1)
            if tools.tab == .history {
                ComposerToolHistory(agent: agent)
            } else {
                TextField("Search names, sources and descriptions", text: $tools.query)
                    .astraCompactField()
                    .focused($searching)
                    .accessibilityIdentifier("composer-tool-search")
                    .onSubmit { tools.accept(select) }
                    .onMoveCommand { direction in
                        if direction == .up || direction == .down { tools.advance(direction == .down ? 1 : -1) }
                    }
                ComposerSuggestions(tools: tools, draft: draft, inline: false, select: select)
                Spacer(minLength: 0)
                Text(verbatim: "Type / or @ to search. " + guidance + " Providers can load items outside these suggestions.")
                    .font(.astra(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.astra(.body))
        .onAppear { searching = true }
        .onChange(of: tools.tab) { _, _ in searching = true }
        .onExitCommand { tools.presented = false }
        .padding(14)
        .frame(width: 404, height: 434, alignment: .topLeading)
    }
}

/// Let the field, disclosure and navigation take their natural heights, then
/// fit the largest complete set of rows in the space left for the scroll view.
private struct ChatResultViewport: Layout {
    let rowEnds: [CGFloat]

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let height = rowEnds.last { $0 <= (proposal.height ?? .infinity) } ?? rowEnds.first ?? 0
        return CGSize(width: proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 438, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

private extension View {
    @ViewBuilder func resultViewport(chatRows: [CGFloat]?, toolHeight: CGFloat?) -> some View {
        if let chatRows {
            ChatResultViewport(rowEnds: chatRows) { self }
        } else {
            frame(height: toolHeight)
        }
    }
}

struct ComposerSuggestions: View {
    let tools: ComposerTools
    let draft: MessageDraft
    let inline: Bool
    let select: (ComposerChoice) -> Void
    var compact = false

    private var showChats: Bool { inline && tools.showingChats }

    private var chatField: some View {
        TextField("Search chats", text: Binding(
            get: { tools.chatFilter ?? "" },
            set: { if tools.chatFilter != nil, $0.utf8.count <= 256 { tools.chatFilter = $0 } }
        ))
        .astraCompactField().font(.astra(.body))
        .accessibilityIdentifier("composer-chat-search")
        // The workspace can choose its graph or first sidebar control before
        // the popup has a native field. Request focus once on window attachment.
        .background(WorkspaceSearchFocus().allowsHitTesting(false))
        .onSubmit { tools.accept(select) }
        .onKeyPress(.downArrow) { tools.advance(1); return .handled }
        .onKeyPress(.upArrow) { tools.advance(-1); return .handled }
        .onExitCommand { tools.update(nil) }
    }

    private var hasChatPages: Bool { !tools.chatAnchors.isEmpty || tools.nextChats != nil }

    private var showChatHeader: Bool {
        showChats && tools.offset == 0 && (tools.chatFilter == nil || hasChatPages || tools.results.isEmpty)
    }

    static let rowHeight: CGFloat = 48
    private static let gap: CGFloat = 3
    private static let heading: CGFloat = 20

    private var chatHeaderHeight: CGFloat {
        guard showChatHeader else { return 0 }
        let heading = tools.chatFilter == nil || hasChatPages
        let message = tools.results.first?.chat == nil
        return heading && message ? 2 * Self.heading + Self.gap : Self.heading
    }

    private func startsTools(_ index: Int, in rows: [ComposerChoice]) -> Bool {
        showChats && rows[index].chat == nil && (index == 0 || rows[index - 1].chat != nil)
    }

    private var rowEnds: [CGFloat] {
        let rows = tools.results
        guard !rows.isEmpty else { return [chatHeaderHeight] }
        var height = showChatHeader ? chatHeaderHeight : -Self.gap
        return rows.indices.prefix(compact ? 4 : 6).map { index in
            if startsTools(index, in: rows) { height += Self.heading + Self.gap }
            height += Self.rowHeight + Self.gap
            return height
        }
    }

    var body: some View {
        let rows = tools.results
        VStack(alignment: .leading, spacing: 5) {
            if tools.chatFilter != nil { chatField }
            if !showChats && tools.loading && !tools.hasChoices {
                HStack { ProgressView().controlSize(.small); Text("Loading skills and tools…") }
            } else {
                if tools.discovering {
                    Text(tools.discoveryStatus ?? "Checking provider tools…").font(.astra(.caption)).foregroundStyle(.secondary)
                }
                if let warning = tools.warning {
                    Text(warning).font(.astra(.caption)).foregroundStyle(.orange)
                }
                if !showChats && rows.isEmpty && tools.warning == nil && !tools.discovering {
                    Text(!tools.hasChoices ? "Add skills or tools in Settings." : "No matching skills or tools.")
                        .foregroundStyle(.secondary)
                } else if showChats || !rows.isEmpty {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: Self.gap) {
                                if showChatHeader { chatsHeader.frame(minHeight: chatHeaderHeight) }
                                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                                    if startsTools(index, in: rows) {
                                        Text("Skills and tools").font(.astra(.caption, weight: .medium))
                                            .frame(maxWidth: .infinity, minHeight: Self.heading, alignment: .leading)
                                            .foregroundStyle(.secondary)
                                    }
                                    Group {
                                        if let chat = row.chat {
                                            ChatReferenceEntry(chat: chat, selected: row.selected(in: draft),
                                                               highlighted: tools.highlight == index) { select(row) }
                                        } else {
                                            entry(row, highlighted: tools.highlight == index && row.enabled)
                                        }
                                    }.id(row.id)
                                }
                                if showChats && tools.loading && !tools.hasChoices {
                                    Text("Loading skills and tools…").foregroundStyle(.secondary)
                                }
                            }
                        }
                        .resultViewport(chatRows: showChats ? rowEnds : nil,
                                        toolHeight: inline ? CGFloat(min(rows.count, 3)) * (Self.rowHeight + Self.gap) : nil)
                        // A position can name a different command after filtering or paging.
                        // Keep scroll targets and accessibility actions tied to the same item.
                        .onChange(of: tools.highlight) { _, index in
                            if rows.indices.contains(index) { proxy.scrollTo(rows[index].id) }
                        }
                        .onChange(of: rows.first?.id) { _, first in
                            if showChatHeader && tools.highlight == 0 {
                                proxy.scrollTo("chats-header", anchor: .top)
                            } else if let first { proxy.scrollTo(first, anchor: .top) }
                        }
                    }
                    .layoutPriority(showChats ? -1 : 0)
                }
                if tools.count > ComposerTools.pageSize {
                    HStack(spacing: 6) {
                        Button("Previous") { tools.page(-1) }.disabled(tools.offset == 0)
                        Spacer()
                        Text("\(tools.offset + 1)–\(tools.offset + rows.count) of \(tools.count)").monospacedDigit()
                        Spacer()
                        Button("Next") { tools.page(1) }.disabled(tools.offset + rows.count >= tools.count)
                    }
                    .astraButtonStyle(.link).font(.astra(.caption))
                    .accessibilityIdentifier("composer-tool-pages")
                }
                if inline && tools.chatFilter == nil && tools.needsDiscovery {
                    Button("Discover provider tools…", action: tools.show)
                        .astraButtonStyle(.link)
                        .accessibilityIdentifier("composer-tool-discover")
                }
                if showChats {
                    Divider()
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 5) {
                            AstraIcon("messages-square", size: 13)
                            Text("Read on demand, including new messages")
                            Spacer(minLength: 6)
                            Text("↩ Choose")
                        }
                        Text("Read on demand, including new messages")
                    }
                    .font(.astra(size: 11)).foregroundStyle(.secondary).padding(5)
                } else if inline {
                    Text("↑↓ Browse    ↩ Choose    Esc Keep typing").font(.astra(.caption)).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer-suggestions")
        .background {
            if showChats { AstraModalAnchor(.overlay) { tools.update(nil) }.accessibilityHidden(true) }
        }
    }

    private var chatsHeader: some View {
        VStack(alignment: .leading, spacing: 3) {
            if tools.chatFilter == nil || hasChatPages {
                HStack(spacing: 5) {
                    if tools.chatFilter == nil {
                        Text("Chats").font(.astra(.caption, weight: .medium))
                            .accessibilityIdentifier("composer-chats-heading")
                    }
                    Spacer(minLength: 4)
                    if !tools.chatAnchors.isEmpty {
                        Button("Newer") { tools.chatPage(older: false) }
                    }
                    if tools.nextChats != nil {
                        Button("Older") { tools.chatPage(older: true) }
                    }
                }
                .astraButtonStyle(.link)
            }
            if let issue = tools.chatWarning {
                Text(issue).foregroundStyle(.orange).accessibilityIdentifier("composer-chats-error")
            } else if tools.findingChats {
                Text("Finding chats…")
            } else if tools.results.first?.chat == nil {
                Text("No matching chats.").accessibilityIdentifier("composer-chats-empty")
            }
        }
        .foregroundStyle(.secondary).font(.astra(.caption))
        .id("chats-header")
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
                            Text(verbatim: row.name).font(.astra(.body, weight: .medium)).lineLimit(1)
                            if tools.recent.contains(row.id) {
                                Text("Recent").font(.astra(.caption2)).foregroundStyle(.secondary)
                            } else if row.assigned && row.enabled && !inline && !selected {
                                Text("Assigned").font(.astra(.caption2)).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Text(verbatim: status).font(.astra(.caption)).lineLimit(1).foregroundStyle(.secondary)
                        }
                        Text(verbatim: row.source + (row.summary.isEmpty ? "" : " · " + row.summary))
                            .font(.astra(.caption)).foregroundStyle(.secondary).lineLimit(inline ? 1 : 2)
                    }
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: Self.rowHeight)
                .background(highlighted ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
            }
            .astraButtonStyle(.plain)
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
                .font(.astra(.subheadline, weight: .medium))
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
                                    Text(verbatim: detail).font(.astra(.caption)).foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Spacer(minLength: 0)
            Text("Providers may omit skill activity. Selecting or mentioning a tool doesn’t confirm a run.")
                .font(.astra(.caption)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("composer-activity")
    }
}
