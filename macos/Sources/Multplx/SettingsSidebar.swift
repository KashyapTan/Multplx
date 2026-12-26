import SwiftUI

struct SettingsSearch {
    var query = "" {
        didSet { if query != oldValue { cursor = 0 } }
    }
    private(set) var cursor = 0
    var filtering: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    mutating func move(_ offset: Int, count: Int) {
        cursor = max(0, min(cursor + offset, count - 1))
    }

    func selected(in results: [SettingsEntry]) -> SettingsEntry? {
        results.indices.contains(cursor) ? results[cursor] : nil
    }
}

struct SettingsSidebar: View {
    let section: SetupSection
    let registry: SettingsRegistry
    let width, height: CGFloat
    @Binding var search: SettingsSearch
    let select: (SetupSection, String?) -> Void
    @FocusState private var focusedSection: SetupSection?
    @FocusState private var searching: Bool

    private var compact: Bool { height < 756 }
    private var rowHeight: CGFloat {
        // Let the extra height go to the hit targets. Shorter windows keep
        // comfortable minimums and scroll instead of squeezing the labels.
        let minimum: CGFloat = compact ? 32 : 35
        let baseline: CGFloat = compact ? 668 : 756
        let extra = floor((height - baseline) / CGFloat(SetupSection.navigation.count))
        return min(37, minimum + max(0, extra))
    }
    private var rowInset: CGFloat { width < 230 ? 8 : 12 }
    private var gutter: AstraScrollGutter { .reserved }

    var body: some View {
        let matches = registry.search(search.query)
        // The track may appear after SwiftUI lays out the rows. Reserve its
        // width inside the outer margin, keeping the search and rows aligned.
        let insets = gutter.insets(15)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: AppBrand.workspaceMark).renderingMode(.template).resizable()
                    .scaledToFit().frame(width: 31, height: 22).accessibilityHidden(true)
                Text("Settings").font(.astra(size: 19, weight: .semibold)).accessibilityAddTraits(.isHeader)
            }
            .padding(.leading, insets.leading + rowInset).frame(height: compact ? 62 : 73)
            searchField(matches).padding(.horizontal, insets.leading)
            ScrollViewReader { proxy in
                AstraScrollView(gutter: gutter) {
                    VStack(alignment: .leading, spacing: compact ? 1 : 2) {
                        if search.filtering { results(matches) }
                        else { navigation }
                    }
                    .padding(insets)
                    .padding(.top, compact ? 12 : 17).padding(.bottom, 14)
                }
                .accessibilityLabel(search.filtering ? "Search results" : "Settings sections")
                .onChange(of: search.selected(in: matches)?.id, initial: true) { _, result in
                    if let result { proxy.scrollTo(result) }
                    else if !search.filtering { proxy.scrollTo(section) }
                }
                .onChange(of: section) { _, next in proxy.scrollTo(next) }
            }
        }
        .frame(width: width)
        .background(AstraStyle.rail)
    }

    private func searchField(_ matches: [SettingsEntry]) -> some View {
        HStack(spacing: 8) {
            Button { searching = true } label: {
                AstraIcon("search", size: 14).foregroundStyle(AstraStyle.muted)
            }
            .buttonStyle(.plain).keyboardShortcut("k", modifiers: .command)
            .accessibilityLabel("Focus settings search")
            TextField("", text: $search.query)
                .textFieldStyle(.plain).focused($searching)
                // AppKit dims the default placeholder a second time. Render
                // the hint in the same full-contrast color as the search icon.
                .overlay(alignment: .leading) {
                    if search.query.isEmpty {
                        Text("Search settings").foregroundStyle(AstraStyle.muted)
                            .lineLimit(1).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .accessibilityLabel("Search settings")
                .accessibilityIdentifier("settings-search")
                .onKeyPress(.downArrow) { move(1, in: matches) }
                .onKeyPress(.upArrow) { move(-1, in: matches) }
                .onSubmit {
                    if let match = search.selected(in: matches) { open(match) }
                }
                .onExitCommand { clear() }
            if !search.query.isEmpty {
                Button { clear() } label: {
                    AstraIcon("x", size: 13).frame(width: 19, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel("Clear search")
                .accessibilityIdentifier("settings-search-clear")
            } else {
                Text("⌘K").font(.astra(size: 12)).foregroundStyle(AstraStyle.muted).accessibilityHidden(true)
            }
        }
        .font(SettingsLayout.secondaryFont)
        .padding(.horizontal, 10).frame(minHeight: 34)
        .background(AstraStyle.base, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(searching ? AstraStyle.muted : AstraStyle.line).allowsHitTesting(false))
        .help("Search settings (⌘K)")
    }

    private func move(_ offset: Int, in matches: [SettingsEntry]) -> KeyPress.Result {
        if search.filtering {
            search.move(offset, count: matches.count)
        } else {
            focusedSection = section
        }
        return .handled
    }

    private func clear() {
        search.query = ""
        searching = false
    }

    private func open(_ match: SettingsEntry) {
        clear()
        select(match.section, match.id)
    }

    @ViewBuilder private func results(_ matches: [SettingsEntry]) -> some View {
        if matches.isEmpty {
            Text("No settings found").font(SettingsLayout.secondaryFont)
                .foregroundStyle(AstraStyle.muted).padding(.horizontal, 9)
                .accessibilityIdentifier("settings-search-empty")
        } else {
            Text(matches.count == 1 ? "1 result" : "\(matches.count.formatted()) results")
                .font(.astra(size: 12, weight: .semibold)).foregroundStyle(AstraStyle.muted)
                .padding(.leading, 9).padding(.bottom, 6)
            ForEach(matches) { match in
                let selected = search.selected(in: matches)?.id == match.id
                Button { open(match) } label: {
                    HStack(alignment: .top, spacing: 9) {
                        match.section.artwork.foregroundStyle(AstraStyle.muted)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: match.label).font(.astra(size: 13, weight: .semibold))
                            Text(verbatim: match.location).font(.astra(size: 12)).foregroundStyle(AstraStyle.muted)
                        }
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).astraSelection(selected)
                .accessibilityLabel(Text(verbatim: match.label + ", " + match.location))
                .accessibilityIdentifier("settings-result-" + match.id)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .id(match.id)
            }
        }
    }

    @ViewBuilder private var navigation: some View {
        ForEach(SetupSection.groups, id: \.name) { group in
            Text(verbatim: group.name)
                .font(.astra(size: 12, weight: .semibold)).foregroundStyle(AstraStyle.muted)
                .padding(.leading, rowInset)
                .padding(.top, group.pages.first == .chat ? 2 : (compact ? 10 : 14))
                .padding(.bottom, compact ? 4 : 5)
                .accessibilityAddTraits(.isHeader)
            ForEach(group.pages) { page in
                Button {
                    clear()
                    select(page, nil)
                } label: {
                    HStack(spacing: 12) {
                        page.artwork.foregroundStyle(section == page ? AstraStyle.text : AstraStyle.muted)
                        Text(verbatim: page.label).font(SettingsLayout.secondaryFont)
                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, rowInset)
                    .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).astraSelection(section == page)
                .keyboardShortcut(page.shortcut.map { KeyboardShortcut(KeyEquivalent(Character($0)), modifiers: [.option, .command]) })
                .focused($focusedSection, equals: page)
                .onMoveCommand { direction in
                    guard direction == .down || direction == .up,
                          let index = SetupSection.navigation.firstIndex(of: page) else { return }
                    let next = index + (direction == .down ? 1 : -1)
                    guard SetupSection.navigation.indices.contains(next) else { return }
                    let destination = SetupSection.navigation[next]
                    select(destination, nil)
                    focusedSection = destination
                }
                .help(page.shortcut.map { page.label + "  ⌥⌘" + $0 } ?? page.label)
                .accessibilityLabel(Text(verbatim: page.label))
                .accessibilityIdentifier(page.identifier)
                .accessibilityAddTraits(section == page ? .isSelected : [])
                .id(page)
            }
        }
    }
}
