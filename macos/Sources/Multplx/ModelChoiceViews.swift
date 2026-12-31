import SwiftUI

extension ChatHarness {
    var settingsName: String { self == .cursor ? packageName : displayName }
}

extension ModelChoice {
    /// Native provider catalogs supply opaque model IDs. Keep punctuation and
    /// case intact so two IDs cannot collapse into the same display string.
    var modelLabel: String { harness.settingsName + " · " + model }
}

extension ModelControl {
    // Hidden in the picker only. Persisted, compatible options travel with
    // their model and are still validated by the host.
    var isServiceTier: Bool { id == "serviceTier" || category == "serviceTier" }

    @MainActor func menuItems(selection: String?, update: @escaping (String?) -> Void) -> [AstraMenuItem] {
        [AstraMenuItem(defaultLabel, selected: selection == nil) { update(nil) }] + values.map { value in
            AstraMenuItem(title(value), selected: selection == value) { update(value) }
        }
    }
}

struct ModelEffortPicker: View {
    var title = "Reasoning effort"
    var identifier = "models-effort"
    let efforts: [String]
    let selection: String?
    var compact = false
    let update: (String?) -> Void

    var body: some View {
        let value = selection.map(ModelChoice.effortName) ?? "Default"
        let values: [String?] = [nil] + efforts.map(Optional.some)
        AstraMenu(title, value: value, style: compact ? .compact : .regular, items: values.map { effort in
            AstraMenuItem(effort.map(ModelChoice.effortName) ?? "Default", selected: selection == effort,
                          id: identifier + "-" + (effort ?? "default")) { update(effort) }
        })
        .accessibilityIdentifier(identifier)
        .layoutPriority(1)
    }
}

/// Fit whole rows to the actual proposed surface. The same measurements
/// determine both the popover's ideal height and the page breaks if AppKit
/// proposes less space. Each page repeats its first provider heading.
struct ModelCatalogLayout: Layout {
    struct Item: Identifiable {
        let id: String
        let width: CGFloat
    }
    struct Row {
        let provider: ChatHarness
        var items: [Item]
        var lines = 1
        var height: CGFloat { 32 + 20 * CGFloat(lines - 1) }
    }
    private let groups: [(provider: ChatHarness, items: [Item])]
    let preferred: CGSize
    let filtering: Bool

    @MainActor init(options: [ModelEditor.ProviderOption], search: String, preferred: CGSize) {
        self.preferred = preferred
        filtering = !search.isEmpty
        let font = NSFont.astra(ofSize: 13, weight: .medium)
        groups = options.map { option in
            let all = search.isEmpty || option.id.packageName.localizedCaseInsensitiveContains(search)
            return (option.id, option.models.compactMap { name in
                guard all || name.localizedCaseInsensitiveContains(search) else { return nil }
                let width = (name as NSString).size(withAttributes: [.font: font]).width
                return Item(id: name, width: width)
            })
        }
    }

    struct Metrics {
        let fontSize, padding: CGFloat
        init(width: CGFloat) {
            fontSize = width < 640 ? 12 : 13
            padding = width < 640 ? 11 : 17
        }
    }

    // 20 pt heading, 8 pt below it, 32 pt chips. Adjacent rows share a
    // 6 pt gutter, while a provider change introduces a 22 pt divider.
    private func rows(in width: CGFloat, availableHeight: CGFloat) -> [Row] {
        let metrics = Metrics(width: width)
        // Include the checkmark and a rounding allowance. A new selection never reflows a row.
        let inset = metrics.padding * 2 + 2
        let maximumLines = 1 + Int(min(4, max(0, availableHeight - Self.toolsHeight - 60) / 20))
        var result: [Row] = []
        for group in groups {
            var line = Row(provider: group.provider, items: [])
            var space = width
            for item in group.items {
                let textWidth = ceil(item.width * metrics.fontSize / 13)
                if !line.items.isEmpty && textWidth + inset > space {
                    result.append(line)
                    line = Row(provider: group.provider, items: [])
                    space = width
                }
                if textWidth + inset > width {
                    line.lines = min(maximumLines, Int(ceil(textWidth / max(1, width - inset))))
                }
                line.items.append(item)
                space -= textWidth + inset + 6
            }
            if !line.items.isEmpty { result.append(line) }
        }
        return result
    }

    private func height(of row: Row, after previous: Row?) -> CGFloat {
        guard let previous else { return row.height + 28 }
        return row.height + (row.provider == previous.provider ? 6 : 50)
    }

    private func height(of rows: [Row]) -> CGFloat {
        rows.indices.reduce(0) { $0 + height(of: rows[$1], after: $1 == 0 ? nil : rows[$1 - 1]) }
    }

    static let toolsHeight: CGFloat = 46

    func pages(in size: CGSize) -> [[Row]] {
        let rows = rows(in: size.width, availableHeight: size.height)
        guard filtering || height(of: rows) > size.height else { return [rows] }
        var pages: [[Row]] = []
        var page: [Row] = []
        var used: CGFloat = Self.toolsHeight
        for row in rows {
            if !page.isEmpty && used + height(of: row, after: page.last) > size.height {
                pages.append(page)
                page.removeAll(keepingCapacity: true)
                used = Self.toolsHeight
            }
            used += height(of: row, after: page.last)
            page.append(row)
        }
        pages.append(page)
        return pages
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = min(proposal.width ?? preferred.width, preferred.width)
        let needed = max(32, height(of: rows(in: width, availableHeight: preferred.height))) + (filtering ? Self.toolsHeight : 0)
        let minimum = min(106, needed)
        let height = max(minimum, min(filtering ? preferred.height : needed, proposal.height ?? preferred.height, preferred.height))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

struct ModelChoiceGroups: View {
    let role: ModelRole
    let options: [ModelEditor.ProviderOption]
    let choice: ModelChoice?
    var preferred: CGSize = CGSize(width: 824, height: 610)
    let select: (ModelChoice?, NativeProviderInfo?) -> Void
    @State private var search = ""
    @State private var page: Int?

    var body: some View {
        let layout = ModelCatalogLayout(options: options, search: search, preferred: preferred)
        layout {
            GeometryReader { geometry in
                let pages = layout.pages(in: geometry.size)
                let index = min(page ?? selectedPage(in: pages), pages.count - 1)
                VStack(alignment: .leading, spacing: 0) {
                    if pages.count > 1 || !search.isEmpty { tools(index, count: pages.count) }
                    rows(pages[index], metrics: .init(width: geometry.size.width))
                }
                .onChange(of: search) { page = 0 }
            }
        }
    }

    private func selectedPage(in pages: [[ModelCatalogLayout.Row]]) -> Int {
        guard let choice else { return 0 }
        return pages.firstIndex { rows in
            rows.contains { row in
                row.provider == choice.harness && row.items.contains { $0.id == choice.model }
            }
        } ?? 0
    }

    private func tools(_ index: Int, count: Int) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                AstraIcon("search", size: 14).foregroundStyle(AstraStyle.muted)
                TextField("Filter models", text: $search)
                    .textFieldStyle(.plain).astraKeyboardFocus()
                    .accessibilityLabel("Filter models")
                    .accessibilityIdentifier("models-filter")
                if !search.isEmpty {
                    AstraIconButton("Clear filter", icon: "circle-x", size: 14) { search = "" }
                }
            }
            .padding(.horizontal, 10).frame(height: 34).astraCard(radius: 9)
            if count > 1 {
                AstraIconButton("Previous models", icon: "chevron-left") { page = index - 1 }
                    .disabled(index == 0).accessibilityIdentifier("models-previous")
                Text("\(index + 1) of \(count)").font(SettingsLayout.secondaryFont).monospacedDigit()
                    .fixedSize().accessibilityIdentifier("models-page")
                AstraIconButton("Next models", icon: "chevron-right") { page = index + 1 }
                    .disabled(index == count - 1).accessibilityIdentifier("models-next")
            }
        }
        .frame(height: ModelCatalogLayout.toolsHeight, alignment: .top)
    }

    @ViewBuilder private func rows(_ rows: [ModelCatalogLayout.Row], metrics: ModelCatalogLayout.Metrics) -> some View {
        if rows.isEmpty {
            Text(search.isEmpty ? "No models available. Check Models & accounts in Settings." : "No matching models")
                .font(SettingsLayout.secondaryFont)
                .foregroundStyle(AstraStyle.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        ForEach(rows.indices, id: \.self) { index in
            let row = rows[index]
            if let info = options.first(where: { $0.id == row.provider })?.info {
                if index == 0 || row.provider != rows[index - 1].provider {
                    if index > 0 { Divider().frame(height: 22) }
                    HStack(spacing: 8) {
                        ProviderMark(provider: row.provider, size: 17)
                        Text(row.provider.settingsName)
                            .font(SettingsLayout.rowFont.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                    }
                    .frame(height: 20).padding(.bottom, 8)
                    .accessibilityIdentifier("models-group-" + row.provider.rawValue)
                } else {
                    Color.clear.frame(height: 6)
                }
                HStack(spacing: 6) {
                    ForEach(row.items) { item in
                        let sameProvider = choice?.harness == row.provider
                        chip(item.id, lines: row.lines, metrics: metrics, selected: sameProvider && choice?.model == item.id) {
                            select(ModelChoice(harness: row.provider, model: item.id), info)
                        }
                        .accessibilityIdentifier("models-choice-" + row.provider.rawValue + "-" + item.id)
                        .accessibilityHint(Text(verbatim: row.provider.packageName))
                    }
                }
                .frame(height: row.height)
            }
        }
    }

    private func chip(_ label: String, lines: Int, metrics: ModelCatalogLayout.Metrics,
                      selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: label).font(.astra(size: metrics.fontSize, weight: .medium))
                .lineLimit(lines).truncationMode(.middle)
                .padding(.leading, metrics.padding + (selected ? 6 : 0))
                .padding(.trailing, metrics.padding - (selected ? 6 : 0))
                .overlay(alignment: .leading) {
                    if selected { AstraIcon("check", size: metrics.fontSize - 1).padding(.leading, metrics.padding - 7) }
                }
                .frame(maxHeight: .infinity)
                .foregroundStyle(selected ? AstraStyle.base : AstraStyle.text)
                .astraSelection(false)
                .background(selected ? AstraStyle.text : AstraStyle.card, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Color.clear : AstraStyle.line))
                .contentShape(Rectangle())
        }
        .astraButtonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityLabel(Text(verbatim: label))
        .help(Text(verbatim: label))
    }
}
