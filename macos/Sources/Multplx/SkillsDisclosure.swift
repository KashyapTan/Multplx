import SwiftUI

/// The title and the current decision stay in the same place as details open.
/// Keep the disclosure separate from switches and destructive actions.
struct ExtensionDisclosure: View {
    let name: String
    let status: String?
    let attention: Bool
    let expanded: Bool
    var subtitle: String?
    let toggle: () -> Void
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 9) {
                AstraIcon(expanded ? "chevron-down" : "chevron-right", size: 14)
                    .flipsForRightToLeftLayoutDirection(true).foregroundStyle(AstraStyle.muted)
                Text(verbatim: name).font(.astra(.body, weight: .medium))
                    .lineLimit(expanded ? nil : 1).truncationMode(.middle)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: subtitle == nil || expanded ? .infinity : nil, alignment: .leading)
                if let subtitle, !expanded {
                    Text(verbatim: subtitle).font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading).layoutPriority(-1)
                }
                if let status {
                    HStack(spacing: 5) {
                        if attention {
                            AstraIcon("circle-alert", size: 14)
                        }
                        Text(verbatim: status)
                    }
                    .font(.astra(.callout, weight: .medium))
                    .foregroundStyle(attention ? AstraStyle.text : AstraStyle.muted)
                    .fixedSize()
                }
            }
            .frame(minHeight: 32).padding(.horizontal, 6).contentShape(Rectangle())
        }
        .astraButtonStyle(.plain).astraSelection(false).focusable().astraKeyboardFocus()
        .help(expanded ? "Hide details for \(name)" : "Show details for \(name)")
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        .accessibilityHint(expanded ? "Hide details" : "Show details")
        .onKeyPress(keys: [.leftArrow, .rightArrow, .space, .return], phases: .down) { press in
            if press.key == .space || press.key == .return {
                toggle()
                return .handled
            }
            let open = (press.key == .rightArrow) == (direction == .leftToRight)
            if open != expanded { toggle() }
            return .handled
        }
    }
}

/// Measure the wrapped text at the proposed width. Line breaks, Markdown and
/// long unbroken identifiers all use the same layout as ordinary prose.
struct ExtensionDetailText: View {
    let text: String
    let subject: String
    @State private var full = false

    private var content: some View {
        Text(verbatim: text).font(.astra(.callout)).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        if full {
            content
            Button("Show less") { full = false }.astraButtonStyle(.link)
        } else {
            ViewThatFits(in: .vertical) {
                content
                VStack(alignment: .leading, spacing: 6) {
                    content.lineLimit(3)
                    Button { full = true } label: { Text("Show full \(subject)").underline() }.astraButtonStyle(.link)
                }
            }.frame(maxHeight: 72, alignment: .topLeading)
        }
    }
}
