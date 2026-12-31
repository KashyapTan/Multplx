import SwiftUI

/// Reserve the popover's arrow, shadow and a small screen-edge margin.
/// AppKit can still flip the arrow for a different space or display.
struct AstraMenuPlacement {
    var edge = Edge.top
    var width: CGFloat = 360
    var height: CGFloat = 336

    init() {}

    init(anchor: CGRect, visible: CGRect) {
        let below = anchor.minY - visible.minY
        let above = visible.maxY - anchor.maxY
        edge = below >= 360 || below >= above ? .top : .bottom
        width = max(96, min(width, visible.width - 48))
        height = max(60, min(height, max(below, above) - 36))
    }
}

struct AstraMenuAnchor: NSViewRepresentable {
    @MainActor final class Location {
        weak var view: NSView?

        func placement() -> AstraMenuPlacement {
            guard let view, let owner = view.window, let screen = owner.screen else { return .init() }
            return .init(anchor: owner.convertToScreen(view.convert(view.bounds, to: nil)), visible: screen.visibleFrame)
        }
    }

    let location: Location
    func makeNSView(context: Context) -> NSView {
        let marker = NSView()
        location.view = marker
        return marker
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? { .zero }
}

struct AstraMenuNavigation {
    enum Result: Equatable { case pass, handled, dismiss, choose(Int) }
    private(set) var index: Int?
    var hovered: Int? {
        didSet { if hovered != nil { keyboard = false } }
    }
    var highlight: Int? { hovered ?? index }
    var keyboardHighlight: Int? { keyboard ? index : nil }
    private var keyboard: Bool
    private var prefix = ""
    private var lastKey: TimeInterval = 0

    init(_ items: [AstraMenuItem] = [], keyboard: Bool = true) {
        self.keyboard = keyboard
        index = items.firstIndex { $0.enabled && $0.selected == true } ?? items.firstIndex(where: \.enabled)
    }

    mutating func handle(_ event: NSEvent, items: [AstraMenuItem]) -> Result {
        guard event.modifierFlags.intersection([.control, .command, .option]).isEmpty else { return .pass }
        // Return and the first arrow after a pointer move must act from
        // the same row that the user sees highlighted.
        if let hovered {
            index = hovered
            self.hovered = nil
        }
        // The modal monitor handles arrows and typeahead before SwiftUI.
        // An accepted key restores the cue even after a pointer-open.
        keyboard = true
        let indices = items.indices.filter { items[$0].enabled }
        switch event.keyCode {
        case 48, 53: return .dismiss
        case 36, 49, 76:
            guard !event.isARepeat, let index, indices.contains(index) else { return .handled }
            return .choose(index)
        case 115, 119, 125, 126:
            prefix = ""
            guard let current = index.flatMap({ indices.firstIndex(of: $0) }) else {
                index = indices.first
                return .handled
            }
            switch event.keyCode {
            case 115: index = indices.first
            case 119: index = indices.last
            case 125: index = indices[(current + 1) % indices.count]
            default: index = indices[(current + indices.count - 1) % indices.count]
            }
        default:
            guard let text = event.characters, !text.isEmpty,
                  text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && $0.value < 0xF700 })
            else { return .pass }
            let prior = event.timestamp - lastKey < 0.8 ? prefix : ""
            lastKey = event.timestamp
            func match(_ query: String) -> Int? {
                indices.first { items[$0].title.range(of: query, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil }
            }
            prefix = prior + text
            if match(prefix) == nil { prefix = text }
            if let hit = match(prefix) { index = hit }
        }
        return .handled
    }
}

struct AstraMenuDocument: View {
    let title: String
    let items: [AstraMenuItem]
    @Binding var navigation: AstraMenuNavigation
    let placement: AstraMenuPlacement
    let metrics: AstraMenuDimensions
    let choose: (Int) -> Void

    @AccessibilityFocusState private var voiceFocus: Int?

    var body: some View {
        Group {
            if metrics.scroll {
                ScrollViewReader { proxy in
                    AstraScrollView(gutter: .reserved) {
                        LazyVStack(alignment: .leading, spacing: 2) { rows }
                            .padding(.leading, 6).padding(.vertical, 6)
                    }
                    .frame(height: placement.height)
                    .onChange(of: navigation.index, initial: true) { _, index in
                        if let index { proxy.scrollTo(index) }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 2) { rows }
                    .padding(6).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(width: metrics.width)
        .foregroundStyle(AstraStyle.text)
        .lineLimit(nil)
        .textSelection(.disabled)
        .background(AstraStyle.base)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityIdentifier("astra-menu-options")
        .onChange(of: navigation.index) {
            voiceFocus = navigation.index
        }
    }

    private var rows: some View {
        ForEach(items.indices, id: \.self) { index in
            let item = items[index]
            switch item.kind {
            case .separator:
                Divider().padding(.vertical, 4).accessibilityHidden(true)
            case .header:
                Text(verbatim: item.title).font(.astra(.callout))
                    .foregroundStyle(AstraStyle.muted).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 9).padding(.vertical, 6)
            case .option:
                row(item, index: index)
            }
        }
    }

    private func row(_ item: AstraMenuItem, index: Int) -> some View {
        let active = navigation.keyboardHighlight == index
        return Button(role: item.destructive ? .destructive : nil) { choose(index) } label: {
            HStack(spacing: 8) {
                if let product = item.product { ProviderMark(product: product, size: 15) }
                else if let icon = item.icon { AstraIcon(icon, size: 15) }
                Text(verbatim: item.title)
                    .font(.astra(size: 13, weight: item.selected == true ? .medium : .regular))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let selected = item.selected {
                    AstraIcon("check", size: 14).opacity(selected ? 1 : 0)
                }
            }
            .foregroundStyle(item.destructive ? Color.red : AstraStyle.text)
            .padding(.horizontal, 9).padding(.vertical, 5).frame(minHeight: 30)
            .background(active ? AstraStyle.selection : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .astraButtonStyle(.plain)
        .disabled(!item.enabled)
        .focusEffectDisabled()
        .accessibilityLabel(Text(verbatim: item.title))
        .accessibilityIdentifier(item.id ?? "")
        .accessibilityAddTraits(item.selected == true ? .isSelected : [])
        .accessibilityFocused($voiceFocus, equals: index)
        .onHover { inside in
            if inside && item.enabled { navigation.hovered = index }
            else if navigation.hovered == index { navigation.hovered = nil }
        }
    }

}

/// Measure long labels at the clamped width before reserving a scroll
/// viewport. A single wrapped account name should size to its content.
@MainActor struct AstraMenuDimensions {
    let width: CGFloat
    let scroll: Bool

    init(_ items: [AstraMenuItem], placement: AstraMenuPlacement) {
        let font = NSFont.astra(ofSize: 13, weight: .medium)
        var natural: CGFloat = 164
        var height: CGFloat = 12
        for item in items {
            if item.kind == .separator {
                height += 11
                continue
            }
            // Padding, optional leading mark and trailing check column.
            let inset: CGFloat = 34 + (item.icon == nil && item.product == nil ? 0 : 23)
                + (item.selected == nil ? 0 : 22)
            let limit = max(1, placement.width - inset)
            let rect = (item.title as NSString).boundingRect(
                with: CGSize(width: limit, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
            natural = max(natural, ceil(rect.width) + inset)
            height += max(32, ceil(rect.height) + 14)
        }
        scroll = height > placement.height
        width = min(placement.width, natural + (scroll ? AstraScrollGutter.reserved.width : 0))
    }
}
