import Foundation

extension ChatMessage {
    // The host keeps partial assistant text in "sent" until the provider
    // confirms the turn. A closing fence alone is not a completion signal.
    var allowsVisualizations: Bool { role == .assistant && status == "completed" }

    // Confirm the actual parsed shape before changing message interactions.
    // Quoted examples and incomplete or oversized fences remain code.
    var visualizationBlocks: [ChatMarkdownBlock]? {
        guard allowsVisualizations, ChatVisualization.mayContainPreview(text) else { return nil }
        let blocks = ChatMarkdownBlock.parse(text, renderVisualizations: true)
        return blocks.contains(where: {
            if case .visualization = $0.kind { return true }
            return false
        }) ? blocks : nil
    }
}

/// A display projection of an intentionally labelled Markdown fence.
/// Keep the original message untouched for copy, search, replay and history.
struct ChatVisualization: Equatable {
    static let maximumCount = 3
    static let maximumBytes = 128 * 1024
    static let messageLimit = 512 * 1024
    let language: String
    let source: String

    // Only candidate messages need Markdown source positions. Keep ordinary
    // replies on the existing reader path, including inline code and examples.
    private static let marker = try? NSRegularExpression(
        pattern: #"(?m)^ {0,3}(?:`{3,}|~{3,})[ \t]*(?:html-preview|visualization|mermaid)[ \t]*$"#)
    static func mayContainPreview(_ text: String) -> Bool {
        guard text.utf8.count <= messageLimit,
              text.utf8.contains(UInt8(ascii: "`")) || text.utf8.contains(UInt8(ascii: "~")) else { return false }
        return marker?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func label(for line: Substring) -> String? {
        guard let tag = tag(in: line) else { return nil }
        return tag == "mermaid" ? "Diagram" : "Visualization"
    }

    private static func tag(in line: Substring) -> String? {
        guard let marker = line.first, marker == "`" || marker == "~" else { return nil }
        let opening = line.prefix { $0 == marker }
        guard opening.count >= 3 else { return nil }
        let name = line[opening.endIndex...].trimmingCharacters(in: .whitespaces)
        return ["html-preview", "visualization", "mermaid"].contains(name) ? name : nil
    }

    init?(fence: Substring) {
        // Markdown accepts EOF as the end of a code block. For a preview
        // require a real closing line with the original delimiter and width.
        func lineBreak(_ value: Character) -> Bool { value == "\n" || value == "\r" || value == "\r\n" }
        guard let start = fence.firstIndex(where: lineBreak),
              let end = fence.lastIndex(where: lineBreak), start < end,
              let tag = Self.tag(in: fence[..<start]) else { return nil }
        let opening = fence.prefix { $0 == fence.first }
        let lastLine = fence[fence.index(after: end)...]
        let closing = lastLine.drop(while: { $0 == " " })
        let width = closing.prefix { $0 == fence.first }.count
        guard !lastLine.hasPrefix("    "), width >= opening.count,
              closing.dropFirst(width).allSatisfy({ $0 == " " || $0 == "\t" }) else { return nil }
        let body = fence[fence.index(after: start)..<end]
        guard body.utf8.count <= Self.maximumBytes, !body.utf8.contains(0),
              body.contains(where: { !$0.isWhitespace }) else { return nil }
        if tag == "mermaid" {
            language = "mermaid"
        } else {
            guard let kind = Self.markupLanguage(body) else { return nil }
            language = kind
        }
        source = String(body)
    }

    // Reject obvious truncation. This is a presentation check, never a
    // sanitizer. Only the offline ArtifactHTML policy can display markup.
    private static func markupLanguage(_ body: Substring) -> String? {
        let markup = body.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard markup.first == "<", markup.last == ">" else { return nil }
        let root = markup.dropFirst().prefix { $0.isLetter || $0.isNumber || $0 == "-" }
        if root == "svg" { return markup.hasSuffix("</svg>") ? "svg" : nil }
        if markup.hasPrefix("<!doctype html>") { return markup.hasSuffix("</html>") ? "html" : nil }
        guard !root.isEmpty, root.count < 64, markup.contains("</\(root)>") else { return nil }
        return "html"
    }
}
