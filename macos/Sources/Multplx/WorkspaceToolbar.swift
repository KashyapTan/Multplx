import SwiftUI

enum WorkspaceToolbarLayout {
    static let actionWidth: CGFloat = 36
    static let actionHeight: CGFloat = 32
    static let trailingInset: CGFloat = 8
    static let cornerRadius: CGFloat = 8
    static let chatHeaderHeight: CGFloat = 47
}

struct WorkspaceWordmark: View {
    var body: some View {
        HStack(spacing: 7) {
            Image(nsImage: AppBrand.statusMark)
                .foregroundStyle(.primary)
                .offset(y: -0.5)
            Text("MULTPLX")
                .font(.system(size: 12, weight: .semibold))
                .tracking(1.15)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Multplx")
        .accessibilityIdentifier("workspace-wordmark")
    }
}

struct WorkspaceToolbarButton: View {
    let symbol: String
    let label: String
    var help: String? = nil
    var count = 0
    var symbolYOffset: CGFloat = 0
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var focused: Bool
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .offset(y: symbolYOffset)
                .overlay(alignment: .topTrailing) {
                    if count > 0 {
                        Text(count > 99 ? "99+" : String(count))
                            .font(.system(size: 8, weight: .semibold).monospacedDigit())
                            .fixedSize()
                            .offset(x: 8, y: -5)
                            .accessibilityHidden(true)
                    }
                }
                .frame(width: WorkspaceToolbarLayout.actionWidth, height: WorkspaceToolbarLayout.actionHeight)
                .background {
                    if isEnabled && (hovering || focused) {
                        RoundedRectangle(cornerRadius: WorkspaceToolbarLayout.cornerRadius).fill(.primary.opacity(0.10))
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onHover { hovering = $0 }
        .help(help ?? label)
        .accessibilityLabel(label)
        .accessibilityValue(count > 0 ? String(count) : "")
    }
}
