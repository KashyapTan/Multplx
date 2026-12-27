import SwiftUI

@MainActor protocol MediaViewerSource: AnyObject {
    func currentChatImage(_ item: ChatImageItem) -> ChatImageItem?
    func chatImageOriginal(_ item: ChatImageItem) async throws -> ChatImageOriginal
    func canSaveChatImage(_ item: ChatImageItem) -> Bool
    func saveChatImage(_ item: ChatImageItem) async throws
}

extension NativeHostStore: MediaViewerSource {}

/// This presentation retains lightweight references for the turn and the
/// original for the selected page only. Never infer a file path from an ID.
struct MediaViewer: View {
    let items: [ChatImageItem]
    let selectedID: String
    let close: () -> Void
    @Environment(NativeHostStore.self) private var host: NativeHostStore?

    var body: some View {
        MediaViewerPanel(items: items, selectedID: selectedID, source: host, close: close)
    }
}

@MainActor @Observable final class MediaGallery {
    static let readOnlyHint = "This conversation is read-only. You can still copy or download the image."

    let items: [ChatImageItem]
    private(set) var index: Int
    private(set) var token = UUID()
    private(set) var original: ChatImageOriginal?
    private(set) var failed = false
    private(set) var saved = Set<String>()
    private(set) var saving = false
    private(set) var notice: String?

    init(items: [ChatImageItem], selectedID: String) {
        self.items = items
        index = items.firstIndex { $0.id == selectedID } ?? -1
    }

    var selected: ChatImageItem? { items.indices.contains(index) ? items[index] : nil }
    var hasPrevious: Bool { index > 0 && !saving }
    var hasNext: Bool { index >= 0 && index + 1 < items.count && !saving }

    func move(_ step: Int) {
        guard (step == 1 && hasNext) || (step == -1 && hasPrevious) else { return }
        index += step
        reset()
    }

    func reset() {
        token = UUID()
        original = nil
        failed = false
        notice = nil
    }

    func load(from source: (any MediaViewerSource)?) async {
        guard !Task.isCancelled else { return }
        original = nil
        failed = false
        guard let source, let selected, let item = source.currentChatImage(selected) else {
            failed = true
            return
        }
        let request = token
        do {
            let loaded = try await source.chatImageOriginal(item)
            guard !Task.isCancelled, token == request, source.currentChatImage(selected) != nil else { return }
            original = loaded
        } catch {
            if !Task.isCancelled, token == request { failed = true }
        }
    }

    func copy(using source: any MediaViewerSource, to board: NSPasteboard) {
        guard let selected, let item = source.currentChatImage(selected), let original else { return }
        let copied = MediaViewerExport(item.image, original: original)?.copy(to: board) == true
        notice = copied ? "Image copied" : "Couldn’t copy this image. Try downloading it."
    }

    func download(using source: any MediaViewerSource, choose: (MediaViewerExport, Int) -> URL?) async {
        guard !saving, let selected, let item = source.currentChatImage(selected), let original,
              let export = MediaViewerExport(item.image, original: original) else { return }
        notice = nil
        guard let url = choose(export, index + 1), source.currentChatImage(selected) != nil else { return }
        saving = true
        defer { saving = false }
        let success = await PortfolioWork.run { (try? export.write(to: url)) != nil }
        notice = success ? "Original saved" : "Couldn’t save the image. Choose a new name or folder."
    }

    func saveArtifact(_ item: ChatImageItem, using source: any MediaViewerSource) async {
        guard !saving, let selected, selected.id == item.id, original != nil,
              !item.image.saved, !saved.contains(item.id) else { return }
        // A newer execution can still display the same result. Never move a
        // click to that new target between rendering and starting the write.
        guard source.currentChatImage(selected) == item else {
            notice = "The conversation changed. Check the image and try again."
            return
        }
        guard source.canSaveChatImage(item) else {
            notice = Self.readOnlyHint
            return
        }
        saving = true
        notice = nil
        defer { saving = false }
        do {
            try await source.saveChatImage(item)
            saved.insert(item.id)
            notice = "Saved to Artifacts"
        } catch {
            notice = "Save unconfirmed. Check Artifacts before trying again."
        }
    }
}

struct MediaViewerPanel: View {
    let source: (any MediaViewerSource)?
    let close: () -> Void
    var pasteboard: () -> NSPasteboard = { .general }
    var chooseDestination: (MediaViewerExport, Int) -> URL? = { $0.chooseDestination(number: $1) }
    @State private var gallery: MediaGallery
    @FocusState private var focused: Bool

    init(items: [ChatImageItem], selectedID: String, source: (any MediaViewerSource)?, close: @escaping () -> Void) {
        self.source = source
        self.close = close
        _gallery = State(initialValue: MediaGallery(items: items, selectedID: selectedID))
    }

    private var current: ChatImageItem? {
        gallery.selected.flatMap { source?.currentChatImage($0) }
    }

    var body: some View {
        let item = current
        VStack(spacing: 0) {
            header(item)
            Divider()
            content(item).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .font(.astra(.body))
        .foregroundStyle(AstraStyle.text, AstraStyle.muted)
        .background(AstraModalBackdrop(color: AstraStyle.rail, close: close))
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(keys: [.leftArrow, .rightArrow], phases: .down) { key in
            guard key.modifiers.intersection([.command, .control, .shift, .option]).isEmpty else { return .ignored }
            gallery.move(key.key == .leftArrow ? -1 : 1)
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("media-viewer")
        .task(id: gallery.token) { await gallery.load(from: source) }
        .onChange(of: item == nil) { gallery.reset() }
        .onDisappear { gallery.reset() }
    }

    private func header(_ current: ChatImageItem?) -> some View {
        HStack(spacing: 6) {
            if gallery.items.count > 1, gallery.selected != nil {
                AstraIconButton("Previous image", icon: "chevron-left") { gallery.move(-1) }
                    .disabled(!gallery.hasPrevious)
                    .accessibilityIdentifier("media-viewer-previous")
                Text("\(gallery.index + 1) / \(gallery.items.count)").monospacedDigit().fixedSize()
                    .accessibilityLabel("Image \(gallery.index + 1) of \(gallery.items.count)")
                    .accessibilityIdentifier("media-viewer-index")
                AstraIconButton("Next image", icon: "chevron-right") { gallery.move(1) }
                    .disabled(!gallery.hasNext)
                    .accessibilityIdentifier("media-viewer-next")
            } else {
                AstraIcon("image").foregroundStyle(AstraStyle.muted)
                Text("Image").font(.astra(.headline))
            }
            if let item = current, let original = gallery.original {
                Text(verbatim: "\(original.pixels.width) × \(original.pixels.height) · " +
                     item.image.mime.dropFirst("image/".count).uppercased())
                    .font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
                    .lineLimit(1).padding(.leading, 8)
                    .accessibilityIdentifier("media-viewer-metadata")
            }
            Spacer(minLength: 4)
            if gallery.saving { WorkspaceLoading("Saving…") }
            else if current != nil, let notice = gallery.notice {
                Text(verbatim: notice).font(.astra(.callout)).lineLimit(2).layoutPriority(1)
                    .accessibilityIdentifier("media-viewer-notice")
            }
            if let source, let item = current, gallery.original != nil {
                actions(for: item, using: source)
                Divider().frame(height: 18)
            }
            WorkspaceToolbarButton(symbol: "x", label: "Close image", help: "Close image (Esc)", action: close)
                .accessibilityIdentifier("media-viewer-close")
        }
        .padding(.horizontal, 12)
        .frame(height: 50)
        .background(AstraStyle.card)
    }

    private func actions(for item: ChatImageItem, using source: any MediaViewerSource) -> some View {
        let saved = item.image.saved || gallery.saved.contains(item.id)
        let readOnly = !saved && !source.canSaveChatImage(item)
        return HStack(spacing: 4) {
            WorkspaceToolbarButton(symbol: "copy", label: "Copy image") {
                gallery.copy(using: source, to: pasteboard())
            }
            .accessibilityIdentifier("media-viewer-copy")
            WorkspaceToolbarButton(symbol: "download", label: "Download original") {
                Task {
                    guard current?.id == item.id else { return }
                    await gallery.download(using: source, choose: chooseDestination)
                }
            }
            .accessibilityIdentifier("media-viewer-download")
            WorkspaceToolbarButton(symbol: saved ? "check" : "file-plus",
                                   label: saved ? "Saved as artifact" : "Save as artifact",
                                   help: readOnly ? MediaGallery.readOnlyHint : nil) {
                Task { await gallery.saveArtifact(item, using: source) }
            }
            .disabled(saved || readOnly)
            .accessibilityHint(readOnly ? MediaGallery.readOnlyHint : "")
            .accessibilityIdentifier("media-viewer-artifact")
        }
        .disabled(gallery.saving)
    }

    @ViewBuilder private func content(_ current: ChatImageItem?) -> some View {
        if let item = current, let original = gallery.original {
            MediaViewport(image: original.pixels, name: "Image \(gallery.index + 1)",
                          identifier: "media-viewer-image", close: close) { EmptyView() }
                .id(item.id)
        } else if gallery.failed || current == nil {
            VStack(spacing: 10) {
                AstraIcon("circle-alert", size: 28).foregroundStyle(AstraStyle.muted)
                Text("Image unavailable").font(.astra(.title3, weight: .semibold))
                Text("Try loading it again or reopen the conversation.").foregroundStyle(AstraStyle.muted)
                Button("Retry") { gallery.reset() }
                    .buttonStyle(AstraButtonStyle())
                    .accessibilityIdentifier("media-viewer-retry")
            }
            .multilineTextAlignment(.center)
            .padding(20)
        } else {
            WorkspaceLoading("Loading image…")
        }
    }
}
