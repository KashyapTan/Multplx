import SwiftUI

struct FilePreviewImage: View {
    let image: CGImage
    let name: String
    var attachment = false
    var pages: Int = 1
    var page: Binding<Int> = .constant(1)
    @State private var zoom: CGFloat = 1

    private var picture: some View {
        Image(image, scale: 1, label: Text(verbatim: name))
            .resizable()
            .accessibilityIdentifier(attachment ? "attachment-image-preview" : "file-preview-image")
    }

    @ViewBuilder private var canvas: some View {
        if zoom == 1 {
            picture.scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            GeometryReader { viewport in
                let width = CGFloat(image.width)
                let height = CGFloat(image.height)
                let fit = min(viewport.size.width / width, viewport.size.height / height)
                AstraScrollView([.horizontal, .vertical]) {
                    picture.frame(width: width * fit * zoom, height: height * fit * zoom)
                        .frame(minWidth: viewport.size.width, minHeight: viewport.size.height)
                }
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            canvas.padding(16)
            HStack(spacing: 8) {
                if pages > 1 {
                    AstraIconButton("Previous page", icon: "chevron-left") { page.wrappedValue -= 1 }
                        .disabled(page.wrappedValue <= 1)
                    Text("\(page.wrappedValue) / \(pages)")
                        .monospacedDigit()
                        .accessibilityLabel("Page \(page.wrappedValue) of \(pages)")
                    AstraIconButton("Next page", icon: "chevron-right") { page.wrappedValue += 1 }
                        .disabled(page.wrappedValue >= pages)
                    Divider().frame(height: 16)
                }
                AstraIconButton("Zoom out", icon: "minus") { zoom /= 2 }.disabled(zoom <= 1)
                AstraIconButton("Fit to window", icon: "maximize") { zoom = 1 }.disabled(zoom == 1)
                AstraIconButton("Zoom in", icon: "plus") { zoom *= 2 }.disabled(zoom >= 8)
            }
            .fixedSize()
            .padding(.bottom, 10)
        }
        .background(AstraStyle.rail)
    }
}

/// Render one bounded bitmap at a time from the verified bytes. A page's
/// annotations, links, form actions and scripts have no interactive surface.
struct FilePreviewPDF: View {
    let data: Data
    @State private var page = 1
    @State private var result: Page?

    enum Page: Sendable {
        case rendered(CGImage, count: Int)
        case locked
        case invalid
    }

    var body: some View {
        Group {
            switch result {
            case .rendered(let image, let count):
                FilePreviewImage(image: image, name: "Page \(page)", pages: count, page: $page)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("file-preview-pdf")
            case .locked:
                FilePreviewError(title: "Locked PDF", detail: "This document requires a password.")
            case .invalid:
                FilePreviewError(title: "PDF unavailable", detail: "This page could not be rendered.")
            case nil:
                WorkspaceLoading("Loading page…")
            }
        }
        .task(id: page) {
            result = nil
            let rendered = await PortfolioWork.run { [data, page] in Self.render(data, page: page) }
            if !Task.isCancelled { result = rendered }
        }
    }

    nonisolated static func render(_ data: Data, page: Int) -> Page {
        guard let source = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(source) else { return .invalid }
        guard document.isUnlocked else { return .locked }
        guard page >= 1, page <= document.numberOfPages, let sheet = document.page(at: page) else { return .invalid }
        let box = sheet.getBoxRect(.cropBox)
        guard box.width.isFinite, box.height.isFinite, box.origin.x.isFinite, box.origin.y.isFinite,
              box.width >= 1, box.height >= 1, box.width <= 100_000, box.height <= 100_000 else { return .invalid }
        let rotated = sheet.rotationAngle % 180 != 0
        let scale = 3072 / max(box.width, box.height)
        let width = Int(((rotated ? box.height : box.width) * scale).rounded())
        let height = Int(((rotated ? box.width : box.height) * scale).rounded())
        guard width > 0, height > 0, !Task.isCancelled,
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return .invalid }
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(target)
        bitmap.concatenate(sheet.getDrawingTransform(.cropBox, rect: target, rotate: 0, preserveAspectRatio: true))
        bitmap.drawPDFPage(sheet)
        guard let image = bitmap.makeImage() else { return .invalid }
        return .rendered(image, count: document.numberOfPages)
    }
}
