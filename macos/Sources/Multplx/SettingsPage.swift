import SwiftUI

enum SettingsLayout {
    static let rowHeight: CGFloat = 60
    static let sectionSpacing: CGFloat = 32
    static let sectionFont = Font.astra(size: 16, weight: .medium)
    static let secondaryFont = Font.astra(size: 13)
    static let rowFont = Font.astra(size: 14)

    static func sidebarWidth(for width: CGFloat) -> CGFloat {
        // Keep the longest English label on one line alongside the icon,
        // row padding and the reserved track, even at the minimum window size.
        min(257, max(218, floor(width * 0.215)))
    }

    static func margin(for width: CGFloat) -> CGFloat {
        min(50, max(12, floor((width - 680) / 12)))
    }
}

private enum SettingsActiveKey: EnvironmentKey {
    static let defaultValue = true
}

struct SettingsReveal: Equatable {
    let target: String
    // Repeating the same search selection restarts the temporary highlight.
    let request = UUID()
}

private enum SettingsRevealKey: EnvironmentKey {
    static let defaultValue: SettingsReveal? = nil
}

extension EnvironmentValues {
    var settingsPageActive: Bool {
        get { self[SettingsActiveKey.self] }
        set { self[SettingsActiveKey.self] = newValue }
    }

    var settingsReveal: SettingsReveal? {
        get { self[SettingsRevealKey.self] }
        set { self[SettingsRevealKey.self] = newValue }
    }
}

/// A cold settings page can mount before SwiftUI's scroll proxy knows the
/// positions of its rows. Resolve only the requested control, in its own
/// native clip view, once the document and the reserved gutter are laid out.
struct SettingsScrollAnchor: NSViewRepresentable {
    var alignTop = false

    func makeNSView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.alignTop = alignTop
        anchor.setAccessibilityElement(false)
        return anchor
    }

    func updateNSView(_ anchor: Anchor, context: Context) { anchor.schedule() }

    final class Anchor: NSView {
        var alignTop = false
        private var scheduled = false
        private var revealed = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            schedule()
        }

        override func layout() {
            super.layout()
            schedule()
        }

        func schedule() {
            guard window != nil, !scheduled, !revealed else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                scheduled = false
                guard window != nil, !isHiddenOrHasHiddenAncestor, !bounds.isEmpty,
                      let scroll = enclosingScrollView, let document = scroll.documentView else { return }
                let clip = scroll.contentView
                guard !clip.bounds.isEmpty, !document.frame.isEmpty else { return }
                revealed = true
                let row = convert(bounds, to: clip)
                let viewport = clip.bounds
                guard !viewport.contains(row.insetBy(dx: 0, dy: -12)) else { return }
                let target = alignTop ? row.minY : row.midY - viewport.height / 2
                let y = max(document.frame.minY, min(target, document.frame.maxY - viewport.height))
                clip.scroll(to: CGPoint(x: viewport.minX, y: y))
                scroll.reflectScrolledClipView(clip)
            }
        }
    }
}

/// Use the same stable identifier in the registry and on the actual control.
/// Revealing is strictly presentation-only, including for destructive actions.
private struct SettingsTarget: ViewModifier {
    let id: String
    @Environment(\.settingsReveal) private var reveal

    func body(content: Content) -> some View {
        content.overlay {
            if let reveal, reveal.target == id {
                RoundedRectangle(cornerRadius: 8)
                    .fill(AstraStyle.selection)
                    .strokeBorder(AstraStyle.text.opacity(0.65), lineWidth: 1.5)
                    .background(SettingsScrollAnchor().id(reveal.request))
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .id(id)
    }
}

extension View {
    @ViewBuilder func settingsTarget(_ id: String, when active: Bool = true) -> some View {
        if active { modifier(SettingsTarget(id: id)) } else { self }
    }
}

/// Pinned heading. Each destination chooses how to scroll its content so that
/// toolbars, tables and editors can share the remaining height without nesting.
struct SettingsPage<Content: View, Actions: View>: View {
    let section: SetupSection
    private let content: Content
    private let actions: Actions

    init(_ section: SetupSection, @ViewBuilder content: () -> Content,
         @ViewBuilder actions: () -> Actions) {
        self.section = section
        self.content = content()
        self.actions = actions()
    }

    init(_ section: SetupSection, @ViewBuilder content: () -> Content) where Actions == EmptyView {
        self.init(section, content: content) { EmptyView() }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 30) {
            HStack(spacing: 10) {
                Text(verbatim: section.label)
                    .font(.astra(size: 25, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .settingsTarget(section.identifier)
                Spacer(minLength: 0)
                actions
            }
            .padding(.trailing, 55) // Reserve space for the persistent close button.
            .frame(minHeight: 34)
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .font(SettingsLayout.rowFont)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pane-" + section.identifier)
    }
}

struct SettingsGroup<Rows: View>: View {
    let title: String
    private let rows: Rows

    init(_ title: String, @ViewBuilder rows: () -> Rows) {
        self.title = title
        self.rows = rows()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: title).font(SettingsLayout.sectionFont).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 0) { rows }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18).padding(.vertical, 1)
                .astraCard(radius: 11)
        }
    }
}
