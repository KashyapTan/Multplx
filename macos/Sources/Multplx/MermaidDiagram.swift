import CoreText
import Foundation

/// A deliberately small grammar. Every statement must parse and fit before we
/// display anything. Returning nil keeps the original fenced source available.
enum MermaidDiagram {
    enum Failure: Error { case unsupported }

    static func svg(source: String, dark: Bool) -> String? {
        guard source.utf8.count <= 16_384,
              source.unicodeScalars.allSatisfy({ scalar in
                  switch scalar.value {
                  case 9, 10, 13: return true
                  case 0...31, 127...159, 0x202A...0x202E, 0x2066...0x2069, 0xFFFE, 0xFFFF: return false
                  default: return true
                  }
              }) else { return nil }
        var statements: [String] = []
        for line in source.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("%%") {
                guard !text.hasPrefix("%%{") else { return nil }
                continue
            }
            // A Mermaid entity uses the same terminator as a statement.
            // Don't silently split its text or show the raw numeric code.
            if text.contains("#"), text.range(of: #"#[A-Za-z0-9]+;"#, options: .regularExpression) != nil {
                return nil
            }
            var quoted = false
            for part in text.split(whereSeparator: {
                if $0 == "\"" { quoted.toggle() }
                return $0 == ";" && !quoted
            }) {
                let statement = part.trimmingCharacters(in: .whitespaces)
                if !statement.isEmpty { statements.append(statement) }
                guard statements.count <= 192 else { return nil }
            }
        }
        guard let header = statements.first, statements.count > 1 else { return nil }
        let drawing = Drawing(dark: dark)
        let lines = statements.dropFirst()
        if header == "sequenceDiagram" {
            return try? SequenceChart(lines).svg(drawing)
        }
        return try? Flowchart(header, lines).svg(drawing)
    }

    /// Parsers consume a line from left to right. A delimiter can never be
    /// mistaken for a substring of an unrelated directive further down.
    struct Cursor {
        var rest: Substring

        init(_ line: String) { rest = line[...] }

        mutating func space() {
            rest = rest.drop(while: \.isWhitespace)
        }

        mutating func take(_ token: String) -> Bool {
            guard rest.hasPrefix(token) else { return false }
            rest = rest.dropFirst(token.count)
            return true
        }

        mutating func through(_ token: String) throws -> String {
            guard let end = rest.range(of: token) else { throw Failure.unsupported }
            let value = String(rest[..<end.lowerBound])
            rest = rest[end.upperBound...]
            return value
        }

        mutating func identifier() throws -> String {
            space()
            let start = rest.startIndex
            while let c = rest.first {
                if c == "-" {
                    guard let next = rest.dropFirst().first, next.isLetter || next.isNumber else { break }
                } else if !c.isLetter && !c.isNumber && c != "_" { break }
                rest.removeFirst()
            }
            let name = String(rest.base[start..<rest.startIndex])
            guard !name.isEmpty, name.utf8.count <= 96, name != "end" else { throw Failure.unsupported }
            return name
        }
    }

    /// Measure with the same face and size used in the SVG. Typesetting also
    /// handles long tokens, composed characters and CJK without splitting bytes.
    struct Label {
        var lines: [String] = []
        var width = 0
        let size: Int
        var height: Int { lines.count * (size + 5) }

        init(_ text: String, limit: Int = 170, size: Int = 14) throws {
            self.size = size
            let value = text.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
            guard !value.isEmpty, value.utf8.count <= 512,
                  !value.contains("$$"), !value.contains("%%{"), !value.contains("fa:fa-"),
                  value.range(of: #"</?[A-Za-z][^>]*>"#, options: .regularExpression) == nil
            else { throw Failure.unsupported }
            let font = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, CGFloat(size), nil)
            let string = NSAttributedString(string: value, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
            let typesetter = CTTypesetterCreateWithAttributedString(string)
            var start = 0
            while start < string.length {
                let count = CTTypesetterSuggestLineBreak(typesetter, start, Double(limit))
                guard count > 0, lines.count < 6 else { throw Failure.unsupported }
                let range = CFRange(location: start, length: count)
                let line = CTTypesetterCreateLine(typesetter, range)
                width = max(width, Int(ceil(CTLineGetTypographicBounds(line, nil, nil, nil))))
                let content = (value as NSString).substring(with: NSRange(location: start, length: count))
                lines.append(content.trimmingCharacters(in: .whitespacesAndNewlines))
                start += count
            }
            guard width > 0, width <= limit + 24 else { throw Failure.unsupported }
        }
    }

    /// Only label text comes from the diagram. All tag and attribute names,
    /// paths, colors and geometry are owned by the renderer.
    struct Drawing {
        let dark: Bool
        var paper: String { dark ? "#171717" : "#ffffff" }
        var ink: String { dark ? "#f2f2f2" : "#181818" }
        var card: String { dark ? "#282828" : "#f7f7f7" }
        var border: String { dark ? "#6b6b6b" : "#a1a1a1" }
        var line: String { dark ? "#b9b9b9" : "#606060" }
        var accent: String { dark ? "#a4bdf8" : "#3f5e98" }
        var tint: String { dark ? "#263147" : "#edf3ff" }

        func document(_ title: String, width: Int, height: Int, body: String) throws -> String {
            guard width <= 8_192, height <= 8_192, width * height <= 8_000_000,
                  body.utf8.count <= 256_000 else { throw Failure.unsupported }
            return """
            <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 \(width) \(height)" width="\(width)" height="\(height)" role="img">
            <title>\(title)</title>
            <rect width="\(width)" height="\(height)" fill="\(paper)"/>
            <g font-family="Helvetica Neue, Arial, sans-serif" font-weight="500" text-anchor="middle" stroke-linejoin="round" stroke-linecap="round">
            \(body)
            </g></svg>
            """
        }

        func text(_ label: Label, x: Int, y: Int, color: String? = nil) -> String {
            var result = ""
            for (index, line) in label.lines.enumerated() {
                let baseline = y - label.height / 2 + label.size + index * (label.size + 5)
                let escaped = line.replacingOccurrences(of: "&", with: "&amp;", options: .literal)
                    .replacingOccurrences(of: "<", with: "&lt;", options: .literal)
                    .replacingOccurrences(of: ">", with: "&gt;", options: .literal)
                result += #"<text x="\#(x)" y="\#(baseline)" font-size="\#(label.size)" fill="\#(color ?? ink)">\#(escaped)</text>"#
            }
            return result
        }

        func box(x: Int, y: Int, width: Int, height: Int, radius: Int = 8,
                 fill: String? = nil, stroke: String? = nil) -> String {
            #"<rect x="\#(x)" y="\#(y)" width="\#(width)" height="\#(height)" rx="\#(radius)" fill="\#(fill ?? card)" stroke="\#(stroke ?? border)" stroke-width="1.3"/>"#
        }

        func path(_ d: String, color: String? = nil, fill: String = "none",
                  dashed: Bool = false, thick: Bool = false) -> String {
            let dash = dashed ? #" stroke-dasharray="5 5""# : ""
            return #"<path d="\#(d)" fill="\#(fill)" stroke="\#(color ?? line)" stroke-width="\#(thick ? 3 : 1.6)"\#(dash)/>"#
        }

        func arrow(x: Int, y: Int, dx: Int, dy: Int, open: Bool = false) -> String {
            let a = "\(x - dx * 7 - dy * 4) \(y - dy * 7 + dx * 4)"
            let b = "\(x - dx * 7 + dy * 4) \(y - dy * 7 - dx * 4)"
            return path("M\(a) L\(x) \(y) L\(b)", fill: open ? "none" : line)
        }
    }
}
