import ScrollChrome
import SwiftUI

/// Foundation supplies block boundaries and inline styles. SwiftUI Text only
/// renders the inline styles, so retain the surrounding list and block layout.
struct ChatMarkdownBlock: Identifiable, Equatable {
    enum Kind: Equatable {
        case prose, heading(Int), code, divider, table, visualization(ChatVisualization)
    }

    let id: Int
    var text: AttributedString
    var kind: Kind = .prose
    var marker: String?
    var indent = 0
    var quote = false
    var rows: [[AttributedString]] = []

    static func parse(_ source: String, renderVisualizations: Bool = false) -> [Self] {
        let previews = renderVisualizations && source.utf8.count <= ChatVisualization.messageLimit
        let options = AttributedString.MarkdownParsingOptions(appliesSourcePositionAttributes: previews)
        guard let document = try? AttributedString(markdown: source, options: options), !document.characters.isEmpty else {
            return [Self(id: 0, text: AttributedString(source))]
        }
        var blocks: [Self] = []
        var previousItem: Int?
        var previousTable: Int?
        var previewCount = 0
        for (intent, range) in document.runs[AttributeScopes.FoundationAttributes.PresentationIntentAttribute.self] {
            var content = AttributedString(document[range])
            content[AttributeScopes.FoundationAttributes.PresentationIntentAttribute.self] = nil
            var block = Self(id: blocks.count, text: content)
            var item: (id: Int, ordinal: Int)?
            var tableCell: (row: Int, column: Int)?
            for part in intent?.components ?? [] {
                switch part.kind {
                case .header(let level): block.kind = .heading(level)
                case .codeBlock:
                    if previews, previewCount < ChatVisualization.maximumCount, intent?.components.count == 1,
                       let position = content[AttributeScopes.FoundationAttributes.MarkdownSourcePositionAttribute.self],
                       let range = Range(position, in: source),
                       let preview = ChatVisualization(fence: source[range]) {
                        block.kind = .visualization(preview)
                        previewCount += 1
                    } else {
                        block.kind = .code
                    }
                case .thematicBreak: block.kind = .divider
                case .blockQuote: block.quote = true
                case .listItem(let ordinal):
                    if item == nil { item = (part.identity, ordinal) }
                    block.indent += 1
                case .orderedList, .unorderedList:
                    if let item, block.indent == 1, previousItem != item.id {
                        block.marker = part.kind == .orderedList ? "\(item.ordinal)." : "•"
                    }
                case .tableCell(let column): tableCell = (0, column)
                case .tableRow(let row): tableCell?.row = row
                case .table:
                    guard let cell = tableCell else { continue }
                    if previousTable != part.identity {
                        previousTable = part.identity
                        blocks.append(Self(id: blocks.count, text: "", kind: .table))
                    }
                    let index = blocks.count - 1
                    while blocks[index].rows.count <= cell.row { blocks[index].rows.append([]) }
                    while blocks[index].rows[cell.row].count <= cell.column { blocks[index].rows[cell.row].append("") }
                    blocks[index].rows[cell.row][cell.column] = content
                default: break
                }
            }
            previousItem = item?.id
            if tableCell == nil { blocks.append(block) }
        }
        return blocks
    }
}

extension AttributedString {
    /// SwiftUI's code intent substitutes a system monospace face. Mark inline
    /// snippets with a soft background and inherit the surrounding type size.
    /// Leave the parsed Markdown, links and other emphasis intact.
    var chatInlineText: AttributedString {
        let links = ChatFileLinks.display(self)
        var display = links
        let inline = AttributeScopes.FoundationAttributes.InlinePresentationIntentAttribute.self
        for (value, range) in links.runs[inline] {
            guard let intent = value, intent.contains(.code) else { continue }
            let remaining = intent.subtracting(.code)
            display[range][inline] = remaining.isEmpty ? nil : remaining
            display[range].swiftUI.backgroundColor = Color.primary.opacity(0.09)
        }
        return display
    }
}

enum ChatCodeStyle {
    /// Tabs, aligned columns, diagnostics and text diagrams need stable advances.
    /// Plain commands and ordinary snippets follow the reader's typeface.
    static func needsFixedColumns(_ text: String) -> Bool {
        if text.utf8.contains(9) { return true }
        guard text.contains(where: \.isNewline) else { return false }
        return text.split(whereSeparator: \.isNewline).contains { line in
            let body = line.drop(while: { $0 == " " })
            return body.contains("  ") || body.first == "^" || body.first == "|"
                || body.unicodeScalars.contains { (0x2500...0x257f).contains($0.value) }
        }
    }

    static func font(for text: String, size: CGFloat) -> Font {
        needsFixedColumns(text) ? .system(size: size, design: .monospaced) : .astra(size: size)
    }
}

struct ChatMarkdown: View, Equatable {
    let source: String
    let size: CGFloat
    var palette: ChatPalette? = nil
    var preparedBlocks: [ChatMarkdownBlock]?
    var pasteboardName: NSPasteboard.Name?
    var allowsSideSelection = false

    var body: some View {
        VStack(alignment: .leading, spacing: size * 0.80) {
            ForEach(preparedBlocks ?? ChatMarkdownBlock.parse(source)) { block in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    if block.indent > 0 {
                        Text(verbatim: block.marker ?? "").foregroundStyle(palette?.text.color ?? Color.secondary)
                            .frame(minWidth: size, alignment: .trailing)
                    }
                    body(of: block)
                }
                // Use the whole row so a selected table cell cannot hide the next column.
                .transformAnchorPreference(key: AnswerSelectionAnchor.self, value: .trailing) { item, edge in
                    item?.rowEnd = edge
                }
                .padding(.leading, CGFloat(min(4, max(0, block.indent - 1))) * size + (block.quote ? 12 : 0))
                .overlay(alignment: .leading) {
                    if block.quote { Rectangle().fill(.secondary.opacity(0.45)).frame(width: 2) }
                }
            }
        }
        .font(.astra(size: size, weight: .regular))
        .lineSpacing(size * 0.32)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
    }

    @ViewBuilder private func body(of block: ChatMarkdownBlock) -> some View {
        switch block.kind {
        case .heading(let level):
            inline(block.text, at: size + CGFloat(max(1, 4 - level)) * 2.5, semibold: true)
                .padding(.top, block.id == 0 ? 0 : size * 0.48)
                .accessibilityAddTraits(.isHeader)
                .id(MarkdownHeading(String(block.text.characters)))
        case .code:
            let code = String(block.text.characters).trimmingCharacters(in: .newlines)
            sourceCode(code, at: max(12, size - 2))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(palette?.bubble.color ?? Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        case .visualization(let preview):
            InlineVisualization(language: preview.language, source: preview.source,
                                pasteboard: pasteboardName.map { NSPasteboard(name: $0) } ?? .general)
        case .divider:
            Divider()
        case .table:
            ViewThatFits(in: .horizontal) {
                table(block)
                AstraScrollView(.horizontal) { table(block) }
                    // SwiftUI reserves no space in overlay mode, but Astra's
                    // scrollbar always sits outside the document viewport.
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if NSScroller.preferredScrollerStyle == .overlay {
                            Color.clear
                                .frame(height: AstraScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy))
                                .allowsHitTesting(false)
                        }
                    }
            }
            .padding(.vertical, 5)
        case .prose:
            inline(block.text, at: size)
        }
    }

    @ViewBuilder private func inline(_ text: AttributedString, at points: CGFloat, semibold: Bool = false) -> some View {
        let displayed = text.chatInlineText
        if allowsSideSelection {
            ChatAnswerText(displayed: displayed, style: .init(size: points, lineSpacing: size * 0.32,
                                                               ink: palette?.text, semibold: semibold))
        } else {
            ChatLinkText(displayed).font(.astra(size: points, weight: semibold ? .semibold : .regular))
        }
    }

    @ViewBuilder private func sourceCode(_ code: String, at points: CGFloat) -> some View {
        if allowsSideSelection {
            ChatAnswerText(displayed: AttributedString(code), style: .init(size: points, lineSpacing: size * 0.32,
                ink: palette?.text, fixedColumns: ChatCodeStyle.needsFixedColumns(code)))
        } else {
            Text(verbatim: code).font(ChatCodeStyle.font(for: code, size: points))
        }
    }

    private func table(_ block: ChatMarkdownBlock) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
            ForEach(block.rows.indices, id: \.self) { row in
                GridRow(alignment: .top) {
                    ForEach(block.rows[row].indices, id: \.self) { column in
                        inline(block.rows[row][column], at: size, semibold: row == 0)
                    }
                }
                if row == 0 { Divider().gridCellUnsizedAxes(.horizontal) }
            }
        }
        // Measure all wrapped cells at the same column widths used for drawing.
        // ViewThatFits can scroll the resulting grid if it exceeds the transcript.
        .fixedSize(horizontal: true, vertical: true)
    }
}
