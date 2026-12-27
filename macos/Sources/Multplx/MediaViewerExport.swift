import AppKit
import UniformTypeIdentifiers

/// The host verified these original bytes. Re-encoding the display bitmap
/// would flatten animations, drop metadata and recompress JPEGs.
struct MediaViewerExport: Sendable {
    let type: UTType
    let data: Data

    init?(_ image: ChatImage, original: ChatImageOriginal) {
        guard image.isValid, original.data.count == image.size, let type = image.type else { return nil }
        self.type = type
        data = original.data
    }

    @MainActor
    func copy(to board: NSPasteboard) -> Bool {
        let entry = NSPasteboardItem()
        guard entry.setData(data, forType: .init(type.identifier)) else { return false }
        board.clearContents()
        return board.writeObjects([entry])
    }

    @MainActor
    func chooseDestination(number: Int) -> URL? {
        guard let suffix = type.preferredFilenameExtension else { return nil }
        let panel = NSSavePanel()
        panel.title = "Download original"
        panel.allowedContentTypes = [type]
        panel.allowsOtherFileTypes = false
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = "Image \(number).\(suffix)"
        return panel.runModal() == .OK ? panel.url : nil
    }

    func write(to url: URL) throws {
        guard url.isFileURL, !url.hasDirectoryPath, UTType(filenameExtension: url.pathExtension) == type else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // The only destination comes from the save panel. Don't clobber an
        // existing file or follow a link substituted after the panel closed.
        try data.write(to: url, options: .withoutOverwriting)
    }
}
