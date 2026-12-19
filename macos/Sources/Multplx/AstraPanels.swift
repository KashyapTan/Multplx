import SwiftUI

extension View {
    func astraCard(radius: CGFloat = 12) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        return background(AstraStyle.card, in: shape)
            .overlay(shape.strokeBorder(AstraStyle.line).allowsHitTesting(false))
    }

    func astraPanel() -> some View {
        font(.system(size: 13))
            .foregroundStyle(AstraStyle.text)
            .tint(AstraStyle.text)
            .background(AstraStyle.base)
    }

    func astraField() -> some View {
        textFieldStyle(.plain).padding(10).astraCard(radius: 9)
    }
}

struct AstraLabel: View {
    let text: String
    let icon: String

    init(_ text: String, icon: String) {
        self.text = text
        self.icon = icon
    }

    var body: some View {
        HStack(spacing: 8) {
            AstraIcon(icon)
            Text(verbatim: text)
        }
    }
}

struct AstraSettingRow<Action: View>: View {
    let title: String
    var detail: String? = nil
    var icon: String? = nil
    @ViewBuilder let action: () -> Action

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    description
                    Spacer(minLength: 0)
                    action().fixedSize()
                }
                VStack(alignment: .leading, spacing: 10) {
                    description
                    action()
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.vertical, 14)
        }
    }

    private var description: some View {
        HStack(alignment: .top, spacing: 10) {
            if let icon { AstraIcon(icon).foregroundStyle(AstraStyle.muted) }
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13, weight: .medium))
                if let detail {
                    Text(verbatim: detail).font(.system(size: 12)).foregroundStyle(AstraStyle.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

struct AstraTextSize: View {
    let scope: String
    let value: Int
    let range: ClosedRange<Int>
    let defaultSize: Int
    let set: (Int) -> Void

    var body: some View {
        HStack(spacing: 0) {
            adjust(-1, "Decrease")
            Button { set(defaultSize) } label: {
                Text("\(value) pt").monospacedDigit().frame(width: 48, height: 28).contentShape(Rectangle())
            }
            .help("Reset \(scope) text size")
            .accessibilityLabel("Reset \(scope) text size")
            .accessibilityValue("\(value) points")
            .accessibilityIdentifier("\(scope)-font-size")
            .astraSelection(false)
            adjust(1, "Increase")
        }
        .buttonStyle(.plain).padding(2).astraCard(radius: 9)
    }

    private func adjust(_ delta: Int, _ title: String) -> some View {
        Button { set(value + delta) } label: {
            AstraIcon(delta < 0 ? "minus" : "plus", size: 14)
                .frame(width: 30, height: 28).contentShape(Rectangle())
        }
        .astraSelection(false)
        .disabled(!range.contains(value + delta))
        .help("\(title) \(scope) text size")
        .accessibilityLabel("\(title) \(scope) text size")
    }
}

struct AstraSegment: View {
    let title: String
    let selected: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(selected ? AstraStyle.text : AstraStyle.muted)
                .lineLimit(1).minimumScaleFactor(0.8)
                .padding(.horizontal, 10).frame(minHeight: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .astraSelection(selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
