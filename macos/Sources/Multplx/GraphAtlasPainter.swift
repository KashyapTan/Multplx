import AppKit
import Metal

/// Atlas draws the projected scene in a single instanced batch over a sky
/// shader. Each graph node owns one monochrome label and glyph texture slice.
@MainActor
final class GraphAtlasPainter {
    typealias Failure = GraphOrbitRenderer.Failure
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let paper, sprites: MTLRenderPipelineState
    private var labels: MTLTexture?
    private var content = [GraphCardContent]()
    private var widths = [Float]()
    private var buffers: [MTLBuffer?] = [nil, nil]
    private var bufferIndex = 0
    private(set) var uploads = 0
    private(set) var scene: GraphAtlasScene?

    init(device: MTLDevice, queue: MTLCommandQueue) throws {
        self.device = device
        self.queue = queue
        let library = try device.makeLibrary(source: GraphAtlasShader.source, options: nil)
        func pipeline(_ vertex: String, _ fragment: String, blend: Bool) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: vertex)
            d.fragmentFunction = library.makeFunction(name: fragment)
            guard let color = d.colorAttachments[0] else { throw Failure.allocation }
            color.pixelFormat = .bgra8Unorm
            if blend {
                color.isBlendingEnabled = true
                color.sourceRGBBlendFactor = .sourceAlpha
                color.destinationRGBBlendFactor = .oneMinusSourceAlpha
                color.sourceAlphaBlendFactor = .one
                color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try device.makeRenderPipelineState(descriptor: d)
        }
        paper = try pipeline("background", "paper", blend: false)
        sprites = try pipeline("mesh", "surface", blend: true)
    }

    func setTree(_ tree: GraphOrbitLayout) {
        scene = GraphAtlasScene(tree)
    }

    func hit(_ point: SIMD2<Float>) -> Int { scene?.hit(point) ?? -1 }

    // The texture stores luminance and alpha. The shader uses the same mask
    // in both appearances, so switching appearance does not upload labels.
    static func resolution(_ count: Int) -> Int { count <= 150 ? 2 : 1 }

    func updateCards(_ cards: [GraphCardContent]) throws -> Bool {
        guard cards != content else { return false }
        if cards.count != content.count {
            let scale = Self.resolution(cards.count)
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rg8Unorm, width: 240 * scale, height: 80 * scale, mipmapped: false)
            descriptor.textureType = .type2DArray
            descriptor.arrayLength = cards.count
            descriptor.usage = .shaderRead
            descriptor.storageMode = .private
            labels = device.makeTexture(descriptor: descriptor)
            widths = Array(repeating: 0, count: cards.count)
            content.removeAll()
        }
        guard let labels else { throw Failure.allocation }
        let changed = cards.indices.filter { content.isEmpty || cards[$0] != content[$0] }
        let row = ((labels.width * 2 + 255) / 256) * 256
        let bytes = row * labels.height
        guard let staging = device.makeBuffer(length: changed.count * bytes, options: .storageModeShared),
            let command = queue.makeCommandBuffer(), let blit = command.makeBlitCommandEncoder()
        else { throw Failure.allocation }
        for (offset, i) in changed.enumerated() {
            guard
                let ctx = CGContext(
                    data: staging.contents().advanced(by: bytes * offset), width: labels.width, height: labels.height,
                    bitsPerComponent: 8, bytesPerRow: row, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else {
                blit.endEncoding()
                throw Failure.allocation
            }
            widths[i] = Self.raster(cards[i], in: ctx)
            blit.copy(
                from: staging, sourceOffset: bytes * offset, sourceBytesPerRow: row, sourceBytesPerImage: bytes,
                sourceSize: MTLSize(width: labels.width, height: labels.height, depth: 1), to: labels,
                destinationSlice: i, destinationLevel: 0, destinationOrigin: MTLOrigin())
        }
        blit.endEncoding()
        command.commit()
        content = cards
        uploads += changed.count
        return true
    }

    private static func raster(_ card: GraphCardContent, in ctx: CGContext) -> Float {
        let scale = CGFloat(ctx.width) / 240
        NSGraphicsContext.saveGraphicsState()
        ctx.saveGState()
        defer {
            ctx.restoreGState()
            NSGraphicsContext.restoreGraphicsState()
        }
        ctx.translateBy(x: 0, y: CGFloat(ctx.height))
        ctx.scaleBy(x: scale, y: -scale)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        ctx.clear(CGRect(x: 0, y: 0, width: 240, height: 80))
        func glyph(_ image: NSImage?, _ rect: CGRect, ink: CGFloat = 1) {
            var size = CGRect(origin: .zero, size: CGSize(width: rect.width * scale, height: rect.height * scale))
            guard let mask = image?.cgImage(forProposedRect: &size, context: nil, hints: nil) else { return }
            ctx.saveGState()
            ctx.translateBy(x: rect.minX, y: rect.maxY)
            ctx.scaleBy(x: 1, y: -1)
            let dst = CGRect(origin: .zero, size: rect.size)
            ctx.clip(to: dst, mask: mask)
            ctx.setFillColor(gray: ink, alpha: 1)
            ctx.fill(dst)
            ctx.restoreGState()
        }
        func text(_ title: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ ink: CGFloat, _ weight: NSFont.Weight)
            -> CGFloat
        {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: NSColor(white: ink, alpha: 1),
                .paragraphStyle: style,
            ]
            let value = title as NSString
            let dim = value.size(withAttributes: attrs)
            value.draw(
                in: CGRect(x: x, y: y - dim.height * 0.5, width: 178 - x, height: dim.height + 1), withAttributes: attrs
            )
            return min(180, x + dim.width + 2)
        }
        if card.root {
            glyph(AppBrand.workspaceMark, CGRect(x: 185, y: 13, width: 50, height: 34))
        } else {
            glyph(AstraResources.image("Icons/\(card.icon).svg"), CGRect(x: 186, y: 6, width: 48, height: 48))
        }
        glyph(
            AstraResources.image("Icons/\(card.statusIcon).svg"), CGRect(x: 2, y: 57, width: 13, height: 13),
            ink: card.attention ? 1 : 0.76)
        let name = text(card.title, 2, 13, card.root ? 21 : 17, 0.96, .semibold)
        let role = text(card.root ? card.subtitle : card.role, 2, 37, 13.5, 0.70, .regular)
        let status = text(card.status, 20, 64, 12.8, card.attention ? 0.96 : 0.76, .medium)
        return Float(max(name, role, status))
    }

    func encode(_ camera: GraphUniforms, pass: MTLRenderPassDescriptor, command: MTLCommandBuffer) throws {
        guard let scene, let labels else { throw Failure.allocation }
        scene.project(camera, content, widths)
        let bytes = scene.items.count * MemoryLayout<GraphAtlasScene.Sprite>.stride
        if (buffers[bufferIndex]?.length ?? 0) < bytes {
            buffers[bufferIndex] = device.makeBuffer(length: max(65536, bytes), options: .storageModeShared)
        }
        guard let batch = buffers[bufferIndex], let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            throw Failure.allocation
        }
        bufferIndex = 1 - bufferIndex
        scene.items.withUnsafeBytes { src in
            if let address = src.baseAddress { memcpy(batch.contents(), address, src.count) }
        }
        var data = camera
        encoder.setVertexBytes(&data, length: MemoryLayout<GraphUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&data, length: MemoryLayout<GraphUniforms>.stride, index: 0)
        encoder.setRenderPipelineState(paper)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.setRenderPipelineState(sprites)
        encoder.setVertexBuffer(batch, offset: 0, index: 1)
        encoder.setFragmentTexture(labels, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: scene.items.count)
        encoder.endEncoding()
    }
}
