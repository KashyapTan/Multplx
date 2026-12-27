import ScrollChrome
import SwiftUI

enum AstraMenuStyle {
    case regular, compact, plain, iconOnly
}

struct AstraChoice<Value: Hashable> {
    let value: Value
    let title: String
    let icon: String?
    let product: ProviderProduct?
    let enabled: Bool
    let id: String?

    init(_ value: Value, _ title: String, icon: String? = nil, product: ProviderProduct? = nil,
         enabled: Bool = true, id: String? = nil) {
        self.value = value
        self.title = title
        self.icon = icon
        self.product = product
        self.enabled = enabled
        self.id = id
    }
}

struct AstraPicker<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [AstraChoice<Value>]
    let placeholder: String
    let icon: String?
    let style: AstraMenuStyle

    init(_ title: String, selection: Binding<Value>, options: [AstraChoice<Value>],
         placeholder: String = "Select…", icon: String? = nil, style: AstraMenuStyle = .regular) {
        self.title = title
        _selection = selection
        self.options = options
        self.placeholder = placeholder
        self.icon = icon
        self.style = style
    }

    var body: some View {
        let current = options.first { $0.value == selection }
        AstraMenu(title, value: current?.title ?? placeholder, icon: icon, style: style, items: options.map { choice in
            AstraMenuItem(choice.title, icon: choice.icon, product: choice.product, selected: selection == choice.value,
                          enabled: choice.enabled, id: choice.id) {
                if choice.value != selection { selection = choice.value }
            }
        })
        // A replacement account or project can have the same displayed name.
        .id(options.map(\.value))
    }
}

struct AstraMenuItem {
    enum Kind { case option, header, separator }

    struct Identity: Equatable {
        let id: String?
        let title: String
        let product: ProviderProduct?
        let selected: Bool?
        let enabled: Bool
    }

    var identity: Identity {
        Identity(id: id, title: title, product: product, selected: selected, enabled: enabled)
    }

    let title: String
    let icon: String?
    let product: ProviderProduct?
    let selected: Bool?
    let enabled: Bool
    let destructive: Bool
    let id: String?
    var kind = Kind.option
    let action: () -> Void

    init(_ title: String, icon: String? = nil, product: ProviderProduct? = nil, selected: Bool? = nil,
         enabled: Bool = true, destructive: Bool = false, id: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.product = product
        self.selected = selected
        self.enabled = enabled
        self.destructive = destructive
        self.id = id
        self.action = action
    }

    static func header(_ title: String) -> Self {
        var item = Self(title, enabled: false) {}
        item.kind = .header
        return item
    }

    static var separator: Self {
        var item = Self("", enabled: false) {}
        item.kind = .separator
        return item
    }
}

/// Both value pickers and action lists use the same transient presentation.
/// Keep the presenter mounted while its document owns keyboard navigation.
struct AstraMenu<Label: View>: View {
    let title: String
    let value: String?
    let items: [AstraMenuItem]
    let label: Label
    @Environment(\.isEnabled) private var enabled
    @State private var popup: Popup?
    @State private var navigation = AstraMenuNavigation()
    @State private var location = AstraMenuAnchor.Location()

    init(_ title: String, value: String? = nil, items: [AstraMenuItem], @ViewBuilder label: () -> Label) {
        self.title = title
        self.value = value
        self.items = items
        self.label = label()
    }

    init(_ title: String, value: String? = nil, icon: String? = nil, style: AstraMenuStyle = .regular,
         items: [AstraMenuItem]) where Label == AstraMenuLabel {
        self.init(title, value: value, items: items) {
            AstraMenuLabel(text: value ?? title, icon: icon, style: style)
        }
    }

    // Measure once at opening. Hovering rows must not remeasure the full list.
    private struct Popup: Identifiable {
        let id = UUID()
        let placement: AstraMenuPlacement
        let dimensions: AstraMenuDimensions
    }

    private var presented: Bool { popup != nil }
    private var available: Bool { enabled && items.contains { $0.kind == .option } }

    var body: some View {
        Button(action: show) { label.contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .disabled(!available)
            .focusable(available)
            .onKeyPress(keys: [.space, .return, .downArrow, .upArrow], phases: .down) { key in
                guard key.modifiers.subtracting(.numericPad).isEmpty, available, !presented else { return .ignored }
                show()
                return .handled
            }
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityValue(Text(verbatim: value ?? ""))
            .accessibilityHint("Opens a menu")
            .accessibilityAction(.showMenu, show)
            .background(AstraMenuAnchor(location: location).accessibilityHidden(true))
            .astraPopover(item: $popup, arrowEdge: popup?.placement.edge ?? .top, menuKey: keyDown) { current in
                AstraMenuDocument(title: title, items: items, navigation: $navigation,
                                  placement: current.placement, metrics: current.dimensions, choose: choose)
            }
            .onChange(of: available) { if !available { popup = nil } }
            .onChange(of: presented ? items.map(\.identity) : []) { previous, _ in
                // Never resolve a queued keypress against a replaced option list.
                if !previous.isEmpty && presented { popup = nil }
            }
    }

    private func show() {
        guard available, !presented else { return }
        navigation = AstraMenuNavigation(items)
        let placement = location.placement()
        popup = Popup(placement: placement, dimensions: AstraMenuDimensions(items, placement: placement))
    }

    private func choose(_ index: Int) {
        guard presented, available, items.indices.contains(index), items[index].enabled else { return }
        popup = nil
        items[index].action()
    }

    private func keyDown(_ event: NSEvent) -> Bool {
        guard presented, available else { return false }
        switch navigation.handle(event, items: items) {
        case .pass: return false
        case .dismiss: popup = nil
        case .choose(let index): choose(index)
        case .handled: break
        }
        return true
    }
}

struct AstraMenuLabel: View {
    let text: String
    let icon: String?
    let style: AstraMenuStyle
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    var body: some View {
        let regular = style == .regular
        let shape = RoundedRectangle(cornerRadius: regular ? 9 : 7)
        let bordered = regular || style == .compact
        Group {
            if style == .iconOnly {
                AstraIcon(icon ?? "more-horizontal", size: 16).frame(width: 28, height: 28)
            } else {
                HStack(spacing: regular ? 8 : 5) {
                    if let icon { AstraIcon(icon, size: regular ? 15 : 13) }
                    Text(verbatim: text).font(.astra(size: regular ? 13 : 12, weight: .medium))
                        .lineLimit(1).truncationMode(.middle)
                    AstraIcon("chevron-down", size: regular ? 14 : 12).foregroundStyle(AstraStyle.muted)
                        .layoutPriority(1)
                }
                .padding(.horizontal, regular ? 10 : 6)
                .frame(minHeight: regular ? 32 : 24)
            }
        }
        .foregroundStyle(AstraStyle.text)
        .background(hovering && enabled ? AstraStyle.selection : bordered ? AstraStyle.card : .clear, in: shape)
        .overlay { if bordered { shape.strokeBorder(AstraStyle.line).allowsHitTesting(false) } }
        .onHover { hovering = $0 }
    }
}
