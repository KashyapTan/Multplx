import ScrollChrome
import SwiftUI

extension View {
    func astraSelection(_ selected: Bool) -> some View {
        background(selected ? AstraStyle.selection : .clear, in: RoundedRectangle(cornerRadius: 10))
            .astraRenderTrace(.selection)
    }

    /// Keep the original primitive's action routing, keyboard shortcuts,
    /// role and pressed appearance. Apply feedback to each button, even
    /// when a style is set once on a group of controls.
    func astraButtonStyle(_ style: some PrimitiveButtonStyle) -> some View {
        buttonStyle(AstraPrimitiveStyle(base: style))
    }

    func astraWindowControls() -> some View {
        astraButtonStyle(.automatic)
    }

    func astraControlHover(inverted: Bool = false) -> some View {
        modifier(AstraControlHover(inverted: inverted))
    }
}

private struct AstraPrimitiveStyle<Base: PrimitiveButtonStyle>: PrimitiveButtonStyle {
    let base: Base

    func makeBody(configuration: Configuration) -> some View {
        Button(configuration).buttonStyle(base).astraControlHover()
    }
}

/// Keep pointer feedback local to the control. The selection surface is
/// outside the button style, so hovering never changes the selected row.
private struct AstraControlHover: ViewModifier {
    let inverted: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .opacity(AstraControlAppearance.hoverOpacity(enabled: enabled, hovered: hovered,
                                                        increasedContrast: contrast == .increased))
            .onHover { if hovered != $0 { hovered = $0 } }
            .astraKeyboardFocus(inverted: inverted)
    }
}

/// Some providers return repeated strings without separate row identifiers.
/// Keep duplicates distinct without tying the next row to an array offset.
struct AstraStringItem: Identifiable, Hashable {
    let text: String
    private let occurrence: Int
    var id: Self { self }

    static func rows(_ values: [String]) -> [Self] {
        var occurrences = [String: Int]()
        return values.map { text in
            let occurrence = occurrences[text, default: 0]
            occurrences[text] = occurrence + 1
            return Self(text: text, occurrence: occurrence)
        }
    }
}

struct AstraRefreshIndicator: View {
    let refreshing: Bool
    let label: String

    var body: some View {
        Color.clear.frame(width: 18, height: 18).overlay {
            if refreshing {
                ProgressView().controlSize(.small).accessibilityLabel(label)
            }
        }
    }
}

/// Keep the action name on the native button. The template itself is decorative.
struct AstraIconButton: View {
    let title: String
    let icon: String
    let size: CGFloat
    let minimumTarget: CGFloat
    let targetWidth: CGFloat?
    let selected: Bool
    let role: ButtonRole?
    let help: String?
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    @FocusState private var iconFocused: Bool

    init(_ title: String, icon: String, size: CGFloat = 16, minimumTarget: CGFloat = 24,
         targetWidth: CGFloat? = nil, selected: Bool = false, role: ButtonRole? = nil, help: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.size = size
        self.minimumTarget = minimumTarget
        self.targetWidth = targetWidth
        self.selected = selected
        self.role = role
        self.help = help
        self.action = action
    }

    var body: some View {
        let target = max(minimumTarget, size + 12)
        Button(role: role, action: action) {
            AstraIcon(icon, size: size)
                .frame(width: max(size, targetWidth ?? target), height: target)
                .contentShape(Rectangle())
        }
        .astraButtonStyle(.plain)
        .astraSelection(selected)
        .astraRenderTrace(.icon)
        .focusable(enabled).focused($iconFocused)
        .astraKeyboardFocus(controlFocused: iconFocused)
        .onKeyPress(keys: [.space, .return], phases: .down) { press in
            guard enabled, press.modifiers.isEmpty else { return .ignored }
            action()
            return .handled
        }
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(Text(verbatim: help ?? title))
    }
}

/// Short, optional guidance. Important decisions and warnings stay in the parent view.
struct AstraInfoButton<Content: View>: View {
    let title: String
    private let content: () -> Content
    @State private var presented = false

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    init(_ title: String, detail: String) where Content == Text {
        self.init(title) { Text(verbatim: detail) }
    }

    var body: some View {
        AstraIconButton(title, icon: "info", selected: presented) { presented.toggle() }
            .accessibilityHint("Opens information")
            .astraPopover(isPresented: $presented) { information }
    }

    var information: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: title).font(.astra(.headline)).accessibilityAddTraits(.isHeader)
            // Keep short guidance compact while allowing long notices to scroll.
            let detail = VStack(alignment: .leading, spacing: 8) { content() }
                .font(.astra(.callout)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .vertical) {
                detail
                AstraScrollView { detail }
            }
            .frame(maxHeight: 320)
        }
        .lineLimit(nil)
        .multilineTextAlignment(.leading)
        .frame(width: 280, alignment: .leading)
        .padding(16)
    }
}

/// Optional parent ownership keeps expanded state stable across list recycling.
/// Do not construct expensive details until the user asks for them.
struct AstraDisclosure<Content: View>: View {
    let title: String
    private let expansion: Binding<Bool>?
    private let toggleIdentifier: String?
    private let content: () -> Content
    @State private var localExpansion = false
    @Environment(\.layoutDirection) private var direction
    @Environment(\.isEnabled) private var enabled

    init(_ title: String, isExpanded: Binding<Bool>? = nil, toggleIdentifier: String? = nil,
         @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.expansion = isExpanded
        self.toggleIdentifier = toggleIdentifier
        self.content = content
    }

    var body: some View {
        let state = expansion ?? $localExpansion
        let expanded = state.wrappedValue
        let forward = direction == .leftToRight ? "chevron-right" : "chevron-left"
        VStack(alignment: .leading, spacing: 6) {
            let toggle = Button { state.wrappedValue.toggle() } label: {
                HStack(spacing: 6) {
                    AstraIcon(expanded ? "chevron-down" : forward, size: 13)
                        .foregroundStyle(AstraStyle.muted)
                    Text(verbatim: title).font(.astra(.callout, weight: .medium))
                        .multilineTextAlignment(.leading)
                }
                .padding(.horizontal, 5)
                .frame(minHeight: 26)
                .contentShape(Rectangle())
            }
            .astraButtonStyle(.plain)
            .astraSelection(false)
            .focusable(enabled).astraKeyboardFocus()
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityHint(expanded ? "Hide details" : "Show details")
            .help(Text(verbatim: title))
            .onKeyPress(keys: [.leftArrow, .rightArrow, .space, .return], phases: .down) { press in
                guard enabled, press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty
                else { return .ignored }
                if press.key == .space || press.key == .return {
                    state.wrappedValue.toggle()
                    return .handled
                }
                let open = (press.key == .rightArrow) == (direction == .leftToRight)
                if open != expanded { state.wrappedValue = open }
                return .handled
            }
            // An identifier on the stack would replace the identifiers of
            // controls inside the expanded content on macOS.
            if let toggleIdentifier {
                toggle.accessibilityIdentifier(toggleIdentifier)
            } else {
                toggle
            }
            if expanded { content() }
        }
    }
}

extension NSWindow {
    // Keep the window key for Escape and Tab. On a pointer open, let the
    // window receive keys until the user navigates to a particular button.
    func resolveInitialFocus(_ activation: NSEvent.EventType?, assistiveNavigation: Bool) {
        guard !assistiveNavigation, !(firstResponder is NSText), !(firstResponder is NSTextField) else { return }
        switch activation {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            makeFirstResponder(nil)
        default: break
        }
    }
}

/// Resolve only the initial automatic selection on a pointer presentation.
/// Leave the key-view loop and focus indicators intact for subsequent navigation.
struct AstraPresentationFocus: NSViewRepresentable {
    var activation: NSEvent.EventType?
    var onMount: (NSView) -> Void = { _ in }

    final class Anchor: NSView {
        var activation: NSEvent.EventType?
        private weak var presentationWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, presentationWindow !== window else { return }
            presentationWindow = window
            let event = activation ?? NSApp.currentEvent?.type
            let first = window.firstResponder
            let timestamp = NSApp.currentEvent?.timestamp
            DispatchQueue.main.async { [weak self, weak window] in
                // An intervening click, Tab or programmatic focus change wins
                // over the automatic selection captured on first attachment.
                guard let window, self?.window === window,
                      first == nil || first === window || window.firstResponder === first,
                      NSApp.currentEvent?.type != .keyDown else { return }
                if let next = NSApp.currentEvent, next.timestamp != timestamp,
                   [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyUp].contains(next.type) { return }
                window.resolveInitialFocus(event, assistiveNavigation: NSWorkspace.shared.isVoiceOverEnabled
                                           || NSWorkspace.shared.isSwitchControlEnabled)
            }
        }
    }

    // Only window attachment matters. A full-size native background
    // can hide SwiftUI scroll content from accessibility hit testing.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Anchor, context: Context) -> CGSize? {
        .zero
    }

    func makeNSView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.activation = activation
        onMount(anchor)
        return anchor
    }

    func updateNSView(_ view: Anchor, context: Context) {}
}
