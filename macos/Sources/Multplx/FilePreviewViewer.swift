import ScrollChrome
import SwiftUI

/// Keep the document's transient state scoped to a single file, even when
/// following links inside the same presentation. The caller owns the stack.
struct FilePreviewViewer: View {
    let request: FilePreviewRequest
    let store: PortfolioStore
    var back: (() -> Void)? = nil
    let close: () -> Void

    var body: some View {
        FilePreviewDocument(request: request, store: store, back: back, close: close)
            .id(request)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(AstraStyle.text, AstraStyle.muted)
            .font(.astra(.body))
            .background(AstraStyle.base.ignoresSafeArea())
            .background(AstraModalAnchor(.overlay, close: close))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("file-preview")
    }
}

private struct FilePreviewDocument: View {
    let request: FilePreviewRequest
    let store: PortfolioStore
    let back: (() -> Void)?
    let close: () -> Void
    @State private var result: FilePreviewResult?
    @State private var source = false
    @State private var htmlFailed = false
    @State private var retry = 0

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: retry) {
            result = nil
            if retry > 0 {
                switch request.source {
                case .route, .artifact: await store.refresh()
                default: break
                }
            }
            guard !Task.isCancelled else { return }
            let loaded = await FilePreviewLoader.load(request, store: store)
            guard !Task.isCancelled else { return }
            source = request.line != nil
            htmlFailed = false
            result = loaded
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if let back {
                AstraIconButton("Go back", icon: "chevron-left", size: 18, action: back)
                    .frame(width: 36, height: 32)
                    .accessibilityIdentifier("file-preview-back")
            }
            AstraIcon(fileIcon, size: 17).foregroundStyle(AstraStyle.muted)
            Text(verbatim: request.displayName)
                .font(.astra(size: 14, weight: .semibold))
                .lineLimit(1).truncationMode(.middle)
                .help(Text(verbatim: request.displayName))
                .accessibilityAddTraits(.isHeader)
            if let path = request.path {
                WorkspacePathButton(path: path, actionLabel: request.artifact == nil ? "Copy path" : "Copy artifact path")
            }
            Spacer(minLength: 4)
            if let line = request.line, source {
                Text("Line \(line)").font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
            }
            if canToggleSource {
                if case .html = result, !source {
                    AstraInfoButton("About HTML previews", detail: "Scripts, downloads and external resources are disabled.")
                        .foregroundStyle(AstraStyle.muted)
                }
                AstraIconButton(source ? "Preview" : "View source", icon: source ? "eye" : "file-code", size: 17) {
                    source.toggle()
                }
                .accessibilityIdentifier("file-preview-source")
                Divider().frame(height: 18)
            }
            AstraIconButton("Close preview", icon: "x", size: 18, help: "Close preview (Esc)", action: close)
                .frame(width: 36, height: 32)
                .accessibilityIdentifier(request.attachment == nil ? "file-preview-close" : "attachment-preview-close")
        }
        .padding(.leading, back == nil ? 20 : 10)
        .padding(.trailing, 10)
        .frame(height: 50)
        .background(AstraStyle.card)
    }

    private var fileIcon: String {
        switch result {
        case .html: "file-code"
        case .image: "image"
        case .text where !isProse: "file-code"
        default: "file-text"
        }
    }

    private var canToggleSource: Bool {
        switch result {
        case .html(let text): !htmlFailed && !text.isEmpty
        case .markdown(let text): !text.isEmpty
        case .text(let text): request.isReceipt && !text.isEmpty
        default: false
        }
    }

    private var retryAction: (() -> Void)? {
        switch request.source {
        case .invalid, .relative, .inline: return nil
        case .attachment(let file) where file.url == nil: return nil
        default: return { retry += 1 }
        }
    }

    private var isProse: Bool {
        request.inlineHTML == nil && ["", "txt", "text"].contains(request.fileExtension)
    }

    private func markup(_ text: String) -> String {
        guard request.fileExtension == "svg", request.inlineHTML == nil else { return text }
        // Fit a standalone SVG's viewBox into the preview without rewriting its source.
        return """
        <!doctype html><style>
        html,body{margin:0;width:100%;height:100%}body>svg{display:block;width:100%;height:100%}
        </style>
        \(text)
        """
    }

    private func readingColumn<Content: View>(_ actions: [ChatFileLinks.Action],
                                              @ViewBuilder _ makeContent: () -> Content) -> some View {
        AstraScrollView(gutter: .reserved) {
            makeContent()
                .frame(maxWidth: 760, alignment: .leading)
                .padding(.horizontal, 32)
                .padding(.vertical, 36)
                .frame(maxWidth: .infinity)
        }
        .accessibilityIdentifier(request.isReceipt ? "file-preview-receipt" : "file-preview-markdown")
        .overlay(alignment: .bottomLeading) {
            FilePreviewLinkActions(actions: actions, identifier: "file-preview-link")
        }
        .filePreviewLinks(request: request)
    }

    @ViewBuilder private var content: some View {
        switch result {
        case .html(let text) where !source && !text.isEmpty:
            ArtifactHTML(source: markup(text)) { htmlFailed = true; source = true }
                .accessibilityLabel(request.fileExtension == "svg" ? "SVG preview" : "Static HTML preview")
                .accessibilityIdentifier("file-preview-html")
        case .markdown(let text) where !source && !text.isEmpty:
            let blocks = ChatMarkdownBlock.parse(text)
            readingColumn(ChatFileLinks.Reading(blocks: blocks).actions) {
                ChatMarkdown(source: text, size: 16, preparedBlocks: blocks).equatable()
            }
        case .text(let text) where request.isReceipt && !source && !text.isEmpty:
            let receipt = FilePreviewReceipt(text: text)
            readingColumn(ChatFileLinks.Reading(displayed: receipt.displayed).actions) { receipt }
        case .html(let text), .markdown(let text), .text(let text):
            if text.isEmpty {
                Text("Empty file").foregroundStyle(AstraStyle.muted)
            } else {
                VStack(spacing: 0) {
                    if htmlFailed {
                        AstraLabel("Preview unavailable. Showing source.", icon: "circle-alert")
                            .font(.astra(.callout))
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity)
                            .background(AstraStyle.rail)
                    }
                    FilePreviewText(text: request.inlineSource ?? text, line: request.line, prose: isProse)
                        .frame(maxWidth: isProse ? 824 : .infinity)
                }
            }
        case .image(let image):
            FilePreviewImage(image: image, name: request.displayName,
                             attachment: request.attachment != nil, close: close)
        case .pdf(let data):
            FilePreviewPDF(data: data)
        case .failure(let failure):
            FilePreviewError(title: failure.title, detail: failure.localizedDescription, retry: retryAction)
        case nil:
            WorkspaceLoading("Loading preview…")
        }
    }
}

/// Preserve every report field, including checks and limitations. Only
/// explicit file links are styled and routed on user action.
private struct FilePreviewReceipt: View {
    let displayed: AttributedString

    init(text: String) {
        // The host prefixes Branch/Base/Commit with its absolute checkout.
        // Only abbreviate that metadata line. Source retains the full receipt.
        let preview = text.replacingOccurrences(
            of: #"\n\n/[^\r\n]+(?=\nBranch [^\r\n]+\nBase [^\r\n]+\nCommit [^\r\n]+)"#,
            with: "\n\nWorkspace", options: .regularExpression)
        displayed = ChatFileLinks.display(AttributedString(preview))
    }

    var body: some View {
        ChatLinkText(displayed)
            .font(.astra(size: 15))
            .lineSpacing(5)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}

struct FilePreviewError: View {
    let title: String
    let detail: String
    var retry: (() -> Void)?
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        VStack(spacing: 10) {
            AstraIcon("circle-alert", size: 28).foregroundStyle(AstraStyle.muted)
            Text(verbatim: title).font(.astra(size: 17, weight: .semibold))
            Text(verbatim: detail).foregroundStyle(AstraStyle.muted).textSelection(.enabled)
            if let retry {
                Button("Try again", action: retry).buttonStyle(AstraButtonStyle())
                    .focusable(enabled)
                    .onKeyPress(keys: [.space, .return], phases: .down) { key in
                        guard enabled, key.modifiers.isEmpty else { return .ignored }
                        retry()
                        return .handled
                    }
                    .accessibilityIdentifier("file-preview-retry").padding(.top, 4)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 420)
        .padding(24)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("file-preview-error")
    }
}
