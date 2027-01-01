import SwiftUI

/// Work only on display runs. Copy, editing, source mode and fenced code
/// keep the provider's exact bytes. This never checks which files exist.
enum ChatFileLinks {
    // Foundation leaves a destination with unescaped spaces as plain text.
    // Also recognize explicit local paths in prose, without turning ordinary
    // words, slash commands, web addresses or source code into file links.
    private static let candidates = try? NSRegularExpression(pattern:
        #"(?i)\[([^\[\]\n]{1,256})\]\(((?:[^()\n]|\([^()\n]*\)){1,4096})\)|(?<![\w:/])((?:file:/|sandbox:/|(?:~|\.\.?)?/(?!/))[^\s<>"'`\[\](),;]*\.[\p{L}\p{N}]{1,20}(?::\d+(?::\d+)?)?(?:#[\w-]+)?)(?=$|[\s.…,;!?>\]\)])|`([^`\n]{1,4096})`"#)

    struct Action: Identifiable, Hashable {
        let label: String
        let url: URL
        var id: URL { url }
    }

    /// Match the actual rendered runs, including table cells. Never turn a
    /// code example or an inline diagram's source into a keyboard action.
    struct Reading {
        private(set) var actions: [Action] = []
        private(set) var label = ""
        private var visited: Set<URL> = []

        init(displayed: AttributedString) { append(displayed) }

        init(blocks: [ChatMarkdownBlock]) {
            for block in blocks {
                switch block.kind {
                case .prose, .heading: append(display(block.text))
                case .table:
                    for row in block.rows {
                        for cell in row { append(display(cell)) }
                    }
                case .code, .divider, .visualization: continue
                }
            }
        }

        private mutating func append(_ text: AttributedString) {
            if !label.isEmpty { label.append("\n") }
            label.append(contentsOf: text.characters)
            for (url, range) in text.runs[AttributeScopes.FoundationAttributes.LinkAttribute.self] {
                guard let url, visited.insert(url).inserted else { continue }
                let title = String(text.characters[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else { continue }
                actions.append(Action(label: title, url: url))
            }
        }
    }

    static func actions(in source: String, receipt: Bool = false) -> [Action] {
        if receipt { return Reading(displayed: display(AttributedString(source))).actions }
        return Reading(blocks: ChatMarkdownBlock.parse(source)).actions
    }

    static func display(_ source: AttributedString) -> AttributedString {
        let linkKey = AttributeScopes.FoundationAttributes.LinkAttribute.self
        let imageKey = AttributeScopes.FoundationAttributes.ImageURLAttribute.self
        let inline = AttributeScopes.FoundationAttributes.InlinePresentationIntentAttribute.self
        var output = AttributedString()
        for (url, range) in source.runs[linkKey] {
            let segment = AttributedString(source[range])
            if let url {
                // One label can contain several emphasis runs. Show its
                // destination once and keep web links and anchors unchanged.
                if isWeb(url) || url.absoluteString.hasPrefix("#") {
                    output += segment
                } else if let first = segment.runs.first {
                    output += link(label: String(segment.characters), url: url, attributes: first.attributes)
                }
                continue
            }
            for run in segment.runs {
                let text = String(segment.characters[run.range])
                var item = AttributedString(segment[run.range])
                if let url = run[imageKey] {
                    if !isWeb(url) { item = link(label: text, url: url, attributes: run.attributes) }
                } else if run[inline]?.contains(.code) == true {
                    if let url = localURL(text, inlineCode: true) {
                        item = link(label: nil, url: url, attributes: run.attributes)
                    }
                } else if text.contains("/") || text.contains("](") {
                    item = prose(text, attributes: run.attributes)
                }
                output += item
            }
        }
        return output
    }

    static func isWeb(_ url: URL) -> Bool {
        guard let scheme = url.scheme else { return false }
        return ["https", "http"].contains(scheme.lowercased())
    }

    private static func prose(_ text: String, attributes: AttributeContainer) -> AttributedString {
        var result = AttributedString()
        var cursor = text.startIndex
        let matches = candidates?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []
        for match in matches {
            let explicit = match.range(at: 1).location != NSNotFound
            // Literal receipts keep their backticks. Consume a whole span
            // so a command's last argument never turns into a file button.
            let code = match.range(at: 4).location != NSNotFound
            let destination = code ? 4 : (explicit ? 2 : 3)
            guard let target = Range(match.range(at: destination), in: text),
                  let range = code ? target : Range(match.range, in: text),
                  let label = Range(match.range(at: explicit ? 1 : destination), in: text),
                  let url = localURL(String(text[target]), inlineCode: code) else { continue }
            result += AttributedString(String(text[cursor..<range.lowerBound]), attributes: attributes)
            result += link(label: explicit ? String(text[label]) : nil, url: url, attributes: attributes)
            cursor = range.upperBound
        }
        result += AttributedString(String(text[cursor...]), attributes: attributes)
        return result
    }

    // A bare dotted identifier in code is often an API, not a file. Paths,
    // line references, anchors and explicit Markdown links can use any suffix.
    private static let fileSuffixes: Set<String> = [
        "md", "mdx", "markdown", "txt", "text", "rtf", "rst", "log", "diff", "patch", "csv", "tsv",
        "pdf", "png", "jpeg", "jpg", "gif", "webp", "heic", "tiff", "avif", "bmp", "svg", "ico",
        "htm", "html", "css", "scss", "sass", "less", "svelte", "vue", "js", "ts", "tsx", "jsx", "mjs", "cjs",
        "json", "jsonc", "jsonl", "xml", "plist", "yaml", "yml", "toml", "ini", "conf", "config", "env", "lock",
        "c", "cpp", "cc", "cxx", "h", "hpp", "cs", "swift", "m", "mm", "metal", "xib", "storyboard",
        "rs", "go", "java", "kt", "py", "rb", "php", "lua", "dart", "scala", "sh", "zsh", "bash", "sql", "proto"
    ]

    private static func localURL(_ text: String, inlineCode: Bool = false) -> URL? {
        guard !text.isEmpty, text.utf8.count <= 4096,
              text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let explicit = ["/", "./", "../", "~/", "file:/", "sandbox:/"].contains(where: text.hasPrefix)
        if inlineCode {
            // Keep command arguments, version numbers and expressions intact.
            guard text.range(of: #"\.\p{L}[\p{L}\p{N}]{0,19}(?::\d+(?::\d+)?)?(?:#[\w-]+)?$"#,
                             options: .regularExpression) != nil else { return nil }
            if !text.contains("/"), !text.contains(":"), !text.contains("#"),
               !fileSuffixes.contains((text as NSString).pathExtension.lowercased()) { return nil }
            let parts = text.split(separator: " ")
            if parts.count > 1 {
                guard let first = parts.first, first.contains("/"), !first.contains("/bin/"),
                      !parts.dropFirst().contains(where: { part in
                          ["/", "./", "../", "~/", "-"].contains(where: part.hasPrefix)
                      }),
                      text.rangeOfCharacter(from: CharacterSet(charactersIn: ";|&<>")) == nil else { return nil }
            }
        }
        if !explicit {
            guard !text.contains("://"), !text.hasPrefix("-"),
                  text.range(of: #"^[\p{L}\p{N}._/-][\p{L}\p{N}._/+%() -]*\.[\p{L}\p{N}]{1,20}(?::\d+(?::\d+)?)?(?:#[\w-]+)?$"#,
                             options: .regularExpression) != nil else { return nil }
        }
        let clean = text.replacingOccurrences(of: "\\ ", with: " ")
            .replacingOccurrences(of: #"%(?![A-Fa-f0-9]{2})"#, with: "%25", options: .regularExpression)
        // Preserve existing escapes even when the same target also contains
        // raw spaces or non-ASCII characters. Decode once, at preview time.
        var allowed = CharacterSet.urlPathAllowed
        allowed.insert(charactersIn: "%#?")
        guard let encoded = clean.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: encoded, encodingInvalidCharacters: false), !isWeb(url) else { return nil }
        return url
    }

    private static func link(label: String?, url: URL, attributes: AttributeContainer) -> AttributedString {
        let file = FilePreviewRequest(target: url.absoluteString)
        let name = file.displayName + (file.line.map { ":\($0)" } ?? "")
        let title: String
        // Do not let a purported website or a different filename conceal
        // which local document a click would actually display.
        if let label, label.count <= 40, !label.contains("://"), !label.hasPrefix("/"),
           !label.hasPrefix("~"), !label.hasPrefix("file:"), !label.hasPrefix("sandbox:"),
           label.range(of: #"\.\w{1,20}(?:[#:]\S+)?$"#, options: .regularExpression) == nil,
           label.caseInsensitiveCompare((file.displayName as NSString).deletingPathExtension) != .orderedSame,
           label != name {
            title = "\(label) · \(name)"
        } else {
            title = name
        }
        var item = AttributedString(title, attributes: attributes)
        item[AttributeScopes.FoundationAttributes.ImageURLAttribute.self] = nil
        item[AttributeScopes.FoundationAttributes.LinkAttribute.self] = url
        item[AttributeScopes.AppKitAttributes.ToolTipAttribute.self] = "Preview \(name)"
        item.swiftUI.underlineStyle = .single
        return item
    }
}

/// SwiftUI can synthesize native AX links which expose the destination
/// and bypass the app's action. Keep selection on the styled text
/// and let FilePreviewLinkActions own accessible local navigation.
struct ChatLinkText: View {
    let displayed: AttributedString

    init(_ displayed: AttributedString) { self.displayed = displayed }

    var body: some View {
        if displayed.runs.contains(where: { run in
            guard let url = run[AttributeScopes.FoundationAttributes.LinkAttribute.self] else { return false }
            return !ChatFileLinks.isWeb(url)
        }) {
            Text(displayed)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: String(displayed.characters)))
        } else {
            Text(displayed)
        }
    }
}
