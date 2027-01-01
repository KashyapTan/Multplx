import SwiftUI

/// SwiftUI exposes selectable Markdown as one text node. Give each file
/// destination a keyboard and VoiceOver action without changing text flow
/// or intercepting pointer clicks and selection on the original paragraph.
struct FilePreviewLinkActions: View {
    let actions: [ChatFileLinks.Action]
    let identifier: String

    @Environment(\.openURL) private var openURL
    @Environment(\.isEnabled) private var enabled
    @Environment(FilePreviewNavigation.self) private var previews: FilePreviewNavigation?
    @FocusState private var focused: URL?
    @State private var returnFocus: URL?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            ForEach(Array(actions.enumerated()), id: \.element.id) { index, action in
                let hasVerb = action.label.range(of: "Open ", options: [.anchored, .caseInsensitive]) != nil
                let title = hasVerb ? action.label : "Open " + action.label
                let active = focused == action.url
                Button { activate(action.url) } label: {
                    Text(verbatim: title)
                        .font(.astra(size: 13, weight: .medium))
                        .lineLimit(1).truncationMode(.middle)
                        .padding(.horizontal, 12).frame(height: 30)
                        .foregroundStyle(AstraStyle.base)
                        .background(AstraStyle.text, in: RoundedRectangle(cornerRadius: 8))
                        .opacity(active ? 1 : 0)
                }
                .astraButtonStyle(.plain)
                .focusable(enabled).astraKeyboardFocus()
                .focused($focused, equals: action.url)
                .onKeyPress(keys: [.space, .return], phases: .down) { key in
                    guard enabled, key.modifiers.isEmpty else { return .ignored }
                    activate(action.url)
                    return .handled
                }
                .accessibilityLabel(Text(verbatim: title))
                .accessibilityIdentifier("\(identifier)-\(index)")
                // The buttons overlap. Only the focused action is visible.
                .accessibilityValue(Text(verbatim: active && enabled ? "Keyboard focus" : ""))
                .allowsHitTesting(active)
            }
        }
        .padding(10)
        .onChange(of: enabled) { _, enabled in
            guard enabled, let url = returnFocus else { return }
            returnFocus = nil
            if actions.contains(where: { $0.url == url }) { focused = url }
        }
    }

    private func activate(_ url: URL) {
        guard enabled else { return }
        let fromChat = focused == url && previews?.isPresented == false
        openURL(url)
        if fromChat, previews?.isPresented == true { returnFocus = url }
    }
}
