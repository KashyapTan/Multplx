import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct LocalImagePreviewTests {
    @Test func attachmentKeepsItsIdentifierAndBackdropIgnoresDrags() async throws {
        try await PromptTrackingLoop().run { try await checkAttachment() }
    }

    private func checkAttachment() async throws {
        let context = try #require(CGContext(data: nil, width: 320, height: 480, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 0.35, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 320, height: 480))
        let image = try #require(context.makeImage())
        var closes = 0
        let content = FilePreviewImage(image: image, name: "Portrait", attachment: true, close: { closes += 1 })
        let view = HostedView(content.environment(\.accessibilityEnabled, true), width: 850, height: 540)
        defer { view.close() }
        func canvas() -> MediaCanvasView? { view.views(MediaCanvasView.self).first }
        try await view.wait(for: "attachment") { canvas()?.accessibilityIdentifier() == "attachment-image-preview" }
        let initial = try #require(canvas()?.geometry)
        try await view.pressWidget("Zoom in")
        try await view.wait(for: "magnified") { canvas()?.geometry?.canPan == true }
        try await view.pressWidget("Fit to window")
        try await view.wait(for: "fit") { canvas()?.geometry == initial }
        let margin = CGPoint(x: 32, y: 185)
        let center = CGPoint(x: 425, y: 185)
        try view.clickMessage(center)
        try view.clickMessage(center, draggingTo: margin)
        try view.clickMessage(margin, draggingTo: center)
        #expect(closes == 0)
        try view.clickMessage(margin)
        try await view.wait(for: "closed on deliberate backdrop click") { closes == 1 }
    }
}
