import SwiftUI

/// A completed visual block selected by the chat parser. Keep the model's
/// exact text separate from any markup needed to fit the preview.
struct InlineVisualization: View {
    let language: String
    let source: String
    var pasteboard: NSPasteboard = .general
    @Environment(\.colorScheme) private var scheme

    @Environment(\.chatPalette) private var palette

    var body: some View {
        let colors = palette ?? ChatPalette(text: -1, background: -1, scheme: scheme)
        let input = VisualizationInput(language: language, source: source, dark: colors.surfaceScheme == .dark,
                                       background: colors.background.hex, ink: colors.text.hex)
        VisualizationCard(input: input, pasteboard: pasteboard)
            .id(input)
            // The transcript observes single clicks even when a button handles them.
            .background(ChatMessageHitArea(action: nil))
    }
}

private struct VisualizationInput: Hashable, Sendable {
    let language: String
    let source: String
    let dark: Bool
    let background, ink: String

    private var theme: String {
        """
        :root { --chat-background:\(background); --chat-text:\(ink); color-scheme:\(dark ? "dark" : "light"); }
        html, body { margin:0 !important; padding:0 !important; background:var(--chat-background) !important; }
        html { overflow:auto !important; }
        body { overflow:visible !important; }
        :where(body) { display:flow-root; color:var(--chat-text); font-family:system-ui; }
        :where(svg text:not([fill])) { fill:currentColor; }
        """
    }

    var title: String { language == "html" ? "HTML" : "Diagram" }

    // Parse only on demand. In particular, keep diagram layout out of the
    // main actor's view updates and the measured tail of a long transcript.
    func prepare() async -> VisualizationDocument? {
        guard !Task.isCancelled else { return nil }
        switch language {
        case "html": return VisualizationDocument(html: source, theme: theme)
        case "svg": return VisualizationDocument(svg: source, theme: theme)
        case "mermaid":
            guard let svg = MermaidDiagram.svg(source: source, dark: dark) else { return nil }
            return VisualizationDocument(svg: svg, theme: theme)
        default: return nil
        }
    }
}

private struct VisualizationDocument: Sendable {
    let inline: String
    let full: String
    let dimensions: CGSize?

    init(html: String, theme: String) {
        // In quirks mode short fragments fill the provisional WebKit viewport.
        // Use standards layout for the preview only. Keep source and full view intact.
        let hasDoctype = html.drop(while: { $0.isWhitespace }).prefix(9).lowercased() == "<!doctype"
        inline = (hasDoctype ? "" : "<!doctype html>") + html + "<style>" + theme + "</style>"
        full = html
        dimensions = nil
    }

    init(svg: String, theme: String) {
        let (markup, size) = Self.fitted(svg)
        dimensions = size
        // The SVG keeps its aspect ratio as either viewport changes. In
        // the reader, give large drawings a scrollable natural-size floor.
        func page(minimum: CGSize) -> String {
            """
            <!doctype html><meta charset="utf-8"><style>
            body { margin:0; padding:0; box-sizing:border-box; display:grid; place-items:center;
                grid-template: minmax(0, 1fr) / minmax(0, 1fr);
                width:100%; height:100vh;
                min-width:\(Int(minimum.width))px; min-height:\(Int(minimum.height))px; }
            body > svg { display:block; min-width:0; min-height:0; }
            body > svg[viewBox] { width:100% !important; height:100% !important; }
            \(theme)
            </style><body>\(markup)</body>
            """
        }
        inline = page(minimum: size.map {
            // Fit ordinary diagrams. Keep oversized canvases legible and scrollable.
            CGSize(width: min(4096, $0.width * 0.4), height: min(4096, $0.height * 0.4))
        } ?? .zero)
        full = page(minimum: size.map {
            CGSize(width: min(4096, $0.width * 0.8), height: min(4096, $0.height * 0.8))
        } ?? .zero)
    }

    // Read only numeric sizing hints from a bounded opening tag. Never
    // resolve external entities or load resources to infer an image size.
    private static func fitted(_ svg: String) -> (String, CGSize?) {
        let header = String(svg.prefix(2048).prefix { $0 != ">" })
        func attribute(_ name: String) -> Substring? {
            let pattern = #"(?i)\s\#(name)\s*=\s*["'][^"']+["']"#
            guard let range = header.range(of: pattern, options: .regularExpression) else { return nil }
            return header[range].dropLast().split { $0 == "\"" || $0 == "'" }.last
        }
        func length(_ value: Substring?) -> Double? {
            guard let value, let n = Double(value.hasSuffix("px") ? value.dropLast(2) : value),
                  n.isFinite, n > 0 else { return nil }
            return n
        }
        if let box = attribute("viewBox") {
            let numbers = box.split { $0.isWhitespace || $0 == "," }
            guard numbers.count == 4, let width = length(numbers[2]), let height = length(numbers[3])
            else { return (svg, nil) }
            return (svg, CGSize(width: width, height: height))
        }
        // A fixed-size SVG without a viewBox would clip in a narrow chat.
        // Scale a parent canvas instead of editing the author's coordinates.
        guard let width = length(attribute("width")), let height = length(attribute("height"))
        else { return (svg, nil) }
        return (#"<svg viewBox="0 0 \#(width) \#(height)">\#(svg)</svg>"#, CGSize(width: width, height: height))
    }
}

private struct VisualizationCard: View {
    let input: VisualizationInput
    let pasteboard: NSPasteboard
    @Environment(FilePreviewNavigation.self) private var previews: FilePreviewNavigation?
    @Environment(\.isEnabled) private var enabled
    @Environment(\.chatPalette) private var palette
    @Environment(\.chatTextSize) private var textSize
    @Environment(\.askInSideChat) private var ask
    @Environment(Workspace.self) private var workspace: Workspace?
    @State private var expandedPage: (id: UUID, source: PreviewSelectionOrigin.Source)?
    @State private var visible = false
    @State private var collapsed = false
    @State private var showSource = false
    @State private var failed = false
    @State private var copied = false
    @State private var copyFailed = false
    @State private var document: VisualizationDocument?

    private var rendering: Bool { visible && enabled && !collapsed }
    private var title: String { copyFailed ? "Copy failed" : failed || showSource ? "Source" : input.title }

    @Environment(\.accessibilityEnabled) private var accessible
    @FocusState private var focused: Bool
    @State private var hovering = false
    @State private var cap: CGFloat = 360
    @State private var width: CGFloat = 0
    @State private var measured: CGFloat?

    var body: some View {
        let controls = collapsed || hovering || focused || accessible || failed
        VStack(spacing: 0) {
            if collapsed {
                toolbar
            } else {
                VisualizationViewport(dimensions: document?.dimensions, measured: measured, cap: cap) {
                    ZStack {
                        if rendering {
                            if failed || showSource {
                                source
                            } else if let document {
                                ArtifactHTML(source: document.inline,
                                    fit: input.language == "html" ? .init(width: width, cap: cap) : nil,
                                    onHeight: { measured = $0 }) { failed = true }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .overlay(alignment: .topTrailing) {
                    toolbar.opacity(controls ? 1 : 0).allowsHitTesting(controls)
                }
            }
        }
        .foregroundStyle(palette?.text.color ?? AstraStyle.text)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inline-visualization")
        .onGeometryChange(for: CGSize.self) { proxy in
            CGSize(width: proxy.size.width.rounded(), height: proxy.bounds(of: .scrollView)?.height ?? 600)
        } action: { size in
            width = size.width
            cap = min(540, max(160, (size.height * 0.65).rounded()))
        }
        // Keep only explicit reading choices when a recent reply moves
        // into lazy history. Visibility still owns the embedded view.
        .preference(key: ChatRowInteraction.self, value: collapsed || showSource)
        .preference(key: PreviewSelectionOrigin.self, value: selectionOrigin)
        .onGeometryChange(for: Bool.self) { proxy in
            guard let viewport = proxy.bounds(of: .scrollView) else { return true }
            return viewport.intersects(CGRect(origin: .zero, size: proxy.size))
        } action: { visible = $0 }
        .task(id: rendering) {
            guard rendering, document == nil, !failed else { return }
            let result = await input.prepare()
            guard !Task.isCancelled else { return }
            document = result
            failed = result == nil
        }
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(1.5)); copied = false } catch {}
        }
    }

    // Keep the action on the mounted source card. A different conversation,
    // replaced answer, disabled side chat or unrelated preview cannot inherit it.
    private var selectionOrigin: PreviewSelectionOrigin.Item? {
        guard let expandedPage, previews?.current?.id == expandedPage.id, let ask,
              PreviewSelectionOrigin.Source(workspace) == expandedPage.source else { return nil }
        return .init(page: expandedPage.id, source: expandedPage.source, ask: ask)
    }

    private var toolbar: some View {
        HStack(spacing: 3) {
            Button { collapsed.toggle() } label: {
                HStack(spacing: 7) {
                    AstraIcon(collapsed ? "chevron-right" : "chevron-down", size: 13)
                    Text(verbatim: title).font(.astra(size: 12, weight: .medium)).lineLimit(1)
                }
                .padding(.horizontal, 6).frame(height: 27).contentShape(Rectangle())
            }
            .astraButtonStyle(.plain)
            .astraSelection(false)
            .accessibilityIdentifier("inline-visualization-toggle")
            .accessibilityLabel(collapsed ? "Show visualization" : "Collapse visualization")
            .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
            .accessibilityHint(failed ? "Preview unavailable. Showing the original source." : "")
            .help(collapsed ? "Show visualization" : "Collapse visualization")
            .background(.regularMaterial, in: Capsule())
            Spacer(minLength: 0)
            HStack(spacing: 3) {
                if !failed {
                    AstraIconButton(showSource ? "Show preview" : "Show source",
                                    icon: showSource ? "eye" : "file-code", size: 15) {
                        showSource.toggle()
                        collapsed = false
                    }
                    .accessibilityIdentifier("inline-visualization-source")
                }
                AstraIconButton(copied ? "Source copied" : "Copy source", icon: copied ? "check" : "copy", size: 15) {
                    pasteboard.clearContents()
                    copied = pasteboard.setString(input.source, forType: .string)
                    copyFailed = !copied
                    if copyFailed { collapsed = false; showSource = true }
                }
                .accessibilityIdentifier("inline-visualization-copy")
                if let previews, !failed {
                    AstraIconButton("Expand preview", icon: "maximize", size: 15) {
                        guard let document else { return }
                        let name = input.language == "html" ? "Preview.html" : "Diagram.svg"
                        previews.open(FilePreviewRequest(inlineHTML: document.full, name: name, source: input.source))
                        if input.language == "html", ask != nil, let page = previews.current,
                           let source = PreviewSelectionOrigin.Source(workspace) {
                            expandedPage = (page.id, source)
                        }
                    }
                    .disabled(document == nil)
                    .accessibilityIdentifier("inline-visualization-expand")
                }
            }
            .background(.regularMaterial, in: Capsule())
        }
        .padding(.horizontal, 6)
        .frame(height: 37)
        .focused($focused)
    }

    private var source: some View {
        AstraScrollView {
            Text(verbatim: input.source)
                .font(.system(size: max(12, textSize - 2), design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .accessibilityIdentifier("inline-visualization-code")
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}

/// Keep a stable height across preview and source modes.
private struct VisualizationViewport: Layout {
    let dimensions: CGSize?
    let measured: CGFloat?
    let cap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 540
        let height = dimensions.map { width * $0.height / $0.width } ?? measured ?? max(220, width * 0.55)
        return CGSize(width: width, height: min(cap, max(80, height.rounded(.up))))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}
