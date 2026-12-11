import AppKit
import Metal
import QuartzCore

struct GraphUniforms {
    var orientation, frame, view, options: SIMD4<Float>
}

@MainActor
final class GraphOrbitRenderer {
    enum Failure: Error { case unsupported, allocation }
    let device: MTLDevice
    let queue: MTLCommandQueue
    let canvas = CAMetalLayer()
    private let nodes, paper: MTLRenderPipelineState
    private let test: MTLDepthStencilState
    private var geometry: MTLBuffer?
    private var faces, depth: MTLTexture?
    private var count = 0
    private var families = [Int32]()
    private var cards = [GraphCardContent]()
    private var dark = false
    private let inflight = DispatchSemaphore(value: 2)
    private(set) var draws = 0
    private(set) var uploads = 0

    init() throws {
        guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue() else {
            throw Failure.unsupported
        }
        self.device = gpu
        self.queue = queue
        canvas.device = gpu
        canvas.pixelFormat = .bgra8Unorm
        canvas.isOpaque = true
        canvas.maximumDrawableCount = 2
        let lib = try gpu.makeLibrary(source: GraphOrbitShader.source, options: nil)
        func pipeline(_ vertex: String, _ fragment: String) throws -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = lib.makeFunction(name: vertex)
            descriptor.fragmentFunction = lib.makeFunction(name: fragment)
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            descriptor.depthAttachmentPixelFormat = .depth16Unorm
            return try gpu.makeRenderPipelineState(descriptor: descriptor)
        }
        nodes = try pipeline("mesh", "surface")
        paper = try pipeline("background", "paper")
        let descriptor = MTLDepthStencilDescriptor()
        descriptor.isDepthWriteEnabled = true
        descriptor.depthCompareFunction = .less
        guard let test = gpu.makeDepthStencilState(descriptor: descriptor) else { throw Failure.unsupported }
        self.test = test
    }

    func setTree(_ tree: GraphOrbitLayout) throws {
        let mesh = GraphMesh(tree)
        count = mesh.vertices.count
        guard
            let buffer = device.makeBuffer(
                bytes: mesh.vertices, length: count * MemoryLayout<GraphVertex>.stride,
                options: .storageModeShared)
        else { throw Failure.allocation }
        geometry = buffer
        families = tree.families.map(Int32.init)
    }

    // A monochrome texture slice per visible card, independently refreshed.
    // Queue blits serialize updates with any preceding in-flight camera draws.
    func updateCards(_ content: [GraphCardContent], dark: Bool) throws -> Bool {
        guard content != cards || dark != self.dark else { return false }
        if content.count != cards.count {
            let scale = content.count <= 150 ? 2 : 1
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r8Unorm, width: 242 * scale, height: 104 * scale, mipmapped: false
            )
            d.textureType = .type2DArray
            d.arrayLength = content.count
            d.storageMode = .private
            d.usage = .shaderRead
            faces = device.makeTexture(descriptor: d)
            cards.removeAll()
        }
        guard let faces, let cmd = queue.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder() else {
            throw Failure.allocation
        }
        let row = ((faces.width + 255) / 256) * 256
        let bytes = row * faces.height
        let changed = content.indices.filter { cards.isEmpty || dark != self.dark || content[$0] != cards[$0] }
        guard let buffer = device.makeBuffer(length: bytes * changed.count, options: .storageModeShared) else {
            blit.endEncoding()
            throw Failure.allocation
        }
        for (offset, i) in changed.enumerated() {
            guard
                let context = CGContext(
                    data: buffer.contents().advanced(by: offset * bytes), width: faces.width, height: faces.height,
                    bitsPerComponent: 8, bytesPerRow: row, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                )
            else {
                blit.endEncoding()
                throw Failure.allocation
            }
            content[i].rasterize(in: context, dark: dark)
            blit.copy(
                from: buffer, sourceOffset: offset * bytes, sourceBytesPerRow: row, sourceBytesPerImage: bytes,
                sourceSize: MTLSize(width: faces.width, height: faces.height, depth: 1), to: faces,
                destinationSlice: i, destinationLevel: 0, destinationOrigin: MTLOrigin())
        }
        blit.endEncoding()
        cmd.commit()
        uploads += changed.count
        cards = content
        self.dark = dark
        return true
    }

    func resize(_ size: CGSize, scale: CGFloat) throws {
        let w = max(1, Int(size.width * scale))
        let h = max(1, Int(size.height * scale))
        if depth?.width == w && depth?.height == h { return }
        canvas.contentsScale = scale
        canvas.drawableSize = CGSize(width: w, height: h)
        let d = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth16Unorm, width: w, height: h, mipmapped: false)
        d.storageMode = device.supportsFamily(.apple1) ? .memoryless : .private
        d.usage = .renderTarget
        depth = device.makeTexture(descriptor: d)
        if depth == nil { throw Failure.allocation }
    }

    @discardableResult
    func render(_ camera: GraphUniforms) -> Bool {
        guard let depth, let geometry, let faces, let cmd = queue.makeCommandBuffer(),
            inflight.wait(timeout: .now()) == .success
        else { return false }
        guard let drawable = canvas.nextDrawable() else {
            inflight.signal()
            return false
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        guard let encoder = cmd.makeRenderCommandEncoder(descriptor: pass) else {
            inflight.signal()
            return false
        }
        var data = camera
        encoder.setVertexBytes(&data, length: MemoryLayout<GraphUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&data, length: MemoryLayout<GraphUniforms>.stride, index: 0)
        encoder.setRenderPipelineState(paper)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.setRenderPipelineState(nodes)
        encoder.setDepthStencilState(test)
        encoder.setVertexBuffer(geometry, offset: 0, index: 1)
        encoder.setFragmentTexture(faces, index: 0)
        encoder.setFragmentBytes(families, length: families.count * MemoryLayout<Int32>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count)
        encoder.endEncoding()
        cmd.addCompletedHandler { [inflight] _ in inflight.signal() }
        cmd.present(drawable)
        cmd.commit()
        draws += 1
        return true
    }
}
