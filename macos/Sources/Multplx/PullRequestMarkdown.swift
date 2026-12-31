import SwiftUI

/// Remote PRs never receive chat file actions, live HTML or network-loaded images.
/// Convert GitHub's common disclosure and formatting tags into native blocks.
struct PullRequestMarkdown: View, Equatable {
    let text: String
    let size: CGFloat
    struct Section: Equatable {
        var title: String?
        var body: String
    }

    static func sections(_ raw: String) -> [Section] {
        var result: [Section] = []
        var current = Section(body: "")
        var fence: String?
        var comment = false
        func flush() {
            current.body = current.body.trimmingCharacters(in: .whitespacesAndNewlines)
            if !current.body.isEmpty { result.append(current) }
            current = Section(body: "")
        }
        for line in raw.components(separatedBy: .newlines) {
            let start = line.trimmingCharacters(in: .whitespaces)
            if let marker = fence {
                current.body += line + "\n"
                if start.hasPrefix(marker) { fence = nil }
                continue
            }
            if !comment && (start.hasPrefix("```") || start.hasPrefix("~~~")) {
                fence = String(start.prefix(3))
                current.body += line + "\n"
                continue
            }
            var remainder = line[...]
            var value = ""
            while !remainder.isEmpty {
                if comment {
                    guard let end = remainder.range(of: "-->") else { break }
                    remainder = remainder[end.upperBound...]
                    comment = false
                } else if let begin = remainder.range(of: "<!--") {
                    value += remainder[..<begin.lowerBound]
                    remainder = remainder[begin.upperBound...]
                    comment = true
                } else { value += remainder; break }
            }
            guard !value.isEmpty || start.isEmpty else { continue }
            if value.localizedCaseInsensitiveContains("<details") { flush() }
            if let summary = value.range(of: #"(?i)<summary[^>]*>.*?</summary>"#, options: .regularExpression) {
                current.title = String(value[summary]).replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
                value.removeSubrange(summary)
            }
            let closes = value.localizedCaseInsensitiveContains("</details>")
            if value.contains("<") {
                for (pattern, replacement) in [
                    (#"(?i)<a\s+[^>]*href=["'](https://[^"'\s]+)["'][^>]*>(.*?)</a>"#, "[$2]($1)"),
                    (#"(?i)<img\s+[^>]*alt=["']([^"']+)["'][^>]*>"#, "$1"),
                    (#"(?i)</?(?:strong|b)>"#, "**"), (#"(?i)</?(?:em|i)>"#, "*"),
                    (#"(?i)</?code>"#, "`"), (#"(?i)<br\s*/?>"#, "  \n"),
                    (#"(?i)</?(?:div|p|picture|source|img|a|details|summary|span|sup|sub|table|tbody|thead|tr|td|th)\b[^>]*>"#, " ")
                ] { value = value.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression) }
            }
            current.body += value + "\n"
            if closes { flush() }
        }
        flush()
        return result
    }

    static func blocks(_ source: String) -> [ChatMarkdownBlock] {
        func safe(_ input: AttributedString) -> AttributedString {
            var output = input
            for (url, range) in input.runs[AttributeScopes.FoundationAttributes.LinkAttribute.self] {
                if let url, url.scheme?.lowercased() != "https" || url.host == nil || url.user != nil {
                    output[range][AttributeScopes.FoundationAttributes.LinkAttribute.self] = nil
                }
            }
            return output
        }
        return ChatMarkdownBlock.parse(source, renderVisualizations: true).map { original in
            var block = original
            if case .visualization(let preview) = block.kind, preview.language != "mermaid" {
                block.kind = .code
                block.text = AttributedString(preview.source)
            }
            block.text = safe(block.text)
            block.rows = block.rows.map { $0.map(safe) }
            return block
        }
    }

    var body: some View {
        let sections = Self.sections(text)
        VStack(alignment: .leading, spacing: 12) {
            ForEach(sections.indices, id: \.self) { index in
                let section = sections[index]
                let content = ChatMarkdown(source: section.body, size: size, preparedBlocks: Self.blocks(section.body))
                if let title = section.title {
                    AstraDisclosure(title) { content.padding(.top, 6) }
                } else { content }
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            url.scheme?.lowercased() == "https" && url.host != nil && url.user == nil ? .systemAction : .discarded
        })
    }
}
