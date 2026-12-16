import SwiftUI

/// Publish the workload from the content that already read it. The header
/// never launches its own queries or treats an absent count as a zero.
struct WidgetCount: Equatable, Sendable {
    let count: Int
    let label: String
    var text: String { count > 99 ? "99+" : String(count) }
    var description: String { "\(label): \(count.formatted())" }

    init?(_ count: Int, label: String) {
        guard count > 0, !label.isEmpty else { return nil }
        self.count = count
        self.label = label
    }
}

struct WidgetCountPreference: PreferenceKey {
    static let defaultValue: WidgetCount? = nil
    static func reduce(value: inout WidgetCount?, nextValue: () -> WidgetCount?) {
        value = value ?? nextValue()
    }
}

extension View {
    func widgetCount(_ count: Int, label: String) -> some View {
        preference(key: WidgetCountPreference.self, value: WidgetCount(count, label: label))
    }
}

struct WidgetCountBadge: View {
    let value: WidgetCount

    var body: some View {
        Text(value.text)
            .font(.system(size: 11, weight: .medium).monospacedDigit())
            .padding(.horizontal, 5).frame(minWidth: 17, minHeight: 17)
            .background(.primary.opacity(0.09), in: Capsule())
            .foregroundStyle(.secondary)
            .accessibilityLabel(value.description)
            .help(value.description)
    }
}

enum WidgetGlyph: String, CaseIterable {
    case draft = "pencil-line", queue = "row-queue", question = "row-question", answer = "row-answer"
    case pending = "clock-3", complete = "circle-check"
    case warning = "triangle-alert", review = "row-review", open = "arrow-up-right"
    case blocked = "row-blocked", retry = "rotate-cw", close = "x"
    case resume = "row-resume", verified = "row-verified"
    case link = "row-link", update = "row-update", copy = "copy", paste = "row-paste"
    case remove = "row-remove", branch = "git-branch", pullRequest = "git-pull-request", changes = "row-changes"
    case calendar = "widget-calendar", save = "check", text = "row-text"
    case plus
}

/// A single, tintable state or action with the same name on hover and in VoiceOver.
struct WidgetSymbol: View {
    let glyph: WidgetGlyph
    let label: String

    init(_ glyph: WidgetGlyph, label: String) {
        self.glyph = glyph
        self.label = label
    }

    var body: some View {
        ZStack { AstraIcon(glyph.rawValue, size: 15) }
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .help(label)
    }
}
