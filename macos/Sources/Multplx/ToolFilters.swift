import ScrollChrome
import SwiftUI

enum ToolFilterSizing {
    static let header: CGFloat = 52

    // Leave room for the divider, popover insets and arrow. A too-tall
    // popover flips to the side and can cover the Settings close button.
    static func listHeight(spaceBelow: CGFloat?) -> CGFloat {
        guard let spaceBelow else { return 472 }
        return min(472, max(112, floor(spaceBelow) - header - 40))
    }
}

/// Shared by Tool library, Skills and MCPs. Keep one button mounted as
/// choices change, including when discovery adds another source.
struct ToolFilterButton<Content: View>: View {
    let count: Int
    var spaceBelow: CGFloat? = nil
    let clear: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease").accessibilityHidden(true)
                Text("Filters")
                if count > 0 {
                    Text("\(count)").font(.astra(.caption, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(AstraStyle.base)
                        .frame(minWidth: 18, minHeight: 18)
                        .background(AstraStyle.text, in: Capsule())
                }
            }.lineLimit(1)
        }
        .buttonStyle(AstraButtonStyle())
        .accessibilityLabel("Filters")
        .accessibilityValue(count == 0 ? "None" : "\(count) active")
        .astraPopover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(spacing: 0) {
                HStack {
                    Text("Filters").font(.astra(.headline)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Clear all", action: clear).astraButtonStyle(.plain).disabled(count == 0)
                }.padding(.horizontal, 17).frame(minHeight: ToolFilterSizing.header)
                Divider()
                AstraScrollView {
                    VStack(alignment: .leading, spacing: 0) { content() }
                        .padding(.horizontal, 17)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: ToolFilterSizing.listHeight(spaceBelow: spaceBelow))
                .fixedSize(horizontal: false, vertical: true)
            }
            .font(.astra(.body))
            .frame(width: 350)
            .foregroundStyle(AstraStyle.text).background(AstraStyle.base)
        }
    }
}

struct ToolFilterGroup<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
                .accessibilityAddTraits(.isHeader)
            ToolFilterLayout { content }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 14)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

struct ToolFilterChip: View {
    let title: String
    let selected: Bool
    let product: ProviderProduct?
    let action: () -> Void

    init(_ title: String, selected: Bool, product: ProviderProduct? = nil, action: @escaping () -> Void) {
        self.title = title
        self.product = product
        self.selected = selected
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let product { ProviderMark(product: product, size: 12, inverted: selected) }
                Text(verbatim: title).font(.astra(.callout, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 10).frame(minHeight: 30)
            .foregroundStyle(selected ? AstraStyle.base : AstraStyle.text)
            .background(selected ? AstraStyle.text : .clear, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(AstraStyle.line))
            .contentShape(Rectangle())
        }
        .astraButtonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

private struct ToolFilterLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        layout(proposal.width ?? 316, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = layout(bounds.width, subviews: subviews).frames
        for (view, frame) in zip(subviews, frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       proposal: ProposedViewSize(frame.size))
        }
    }

    private func layout(_ width: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var bottom: CGFloat = 0
        for view in subviews {
            let ideal = view.sizeThatFits(.unspecified)
            let size = ideal.width > width ? view.sizeThatFits(.init(width: width, height: nil)) : ideal
            if x > 0, x + size.width > width {
                x = 0
                y = bottom + 6
            }
            let frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
            frames.append(frame)
            x = frame.maxX + 6
            bottom = max(bottom, frame.maxY)
        }
        return (CGSize(width: width, height: bottom), frames)
    }
}
