import SwiftUI

/// Keep the original text for reading and selection. The short form bounds
/// layout work even when a provider returns a very large, single-line log.
struct AgentDisclosure: View {
    let text: String
    let subject: String
    @State private var expanded = false

    static func preview(_ source: String) -> String? {
        var lines = 1
        var end = source.startIndex
        for character in source.prefix(200) {
            if character.isNewline {
                guard lines < 3 else { break }
                lines += 1
            }
            source.formIndex(after: &end)
        }
        guard end != source.endIndex else { return nil }
        if let paragraph = source[..<end].range(of: "\n\n"), paragraph.lowerBound > source.startIndex {
            end = paragraph.lowerBound
        }
        while end != source.startIndex, source[source.index(before: end)].isWhitespace {
            source.formIndex(before: &end)
        }
        return String(source[..<end]) + "…"
    }

    var body: some View {
        let short = Self.preview(text)
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: expanded ? text : short ?? text)
                .lineLimit(!expanded && short != nil ? 3 : nil)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if short != nil {
                Button(expanded ? "Show less" : "Show full \(subject)") { expanded.toggle() }
                    .astraButtonStyle(.link)
                    .font(.astra(size: 13, weight: .medium))
                    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
