import Metal
import QuartzCore

/// Positions are measured in world points. Project to bottom-left coordinates
/// with frame.xy / 2 + frame.zw + p.xy * view.y / (1 - p.z / view.x),
/// where p is the position rotated by the orientation quaternion.
/// View.zw carry pixel scale and increased contrast. Options contain hover
/// and selection indices, node count and dark appearance.
struct GraphUniforms {
    var orientation, frame, view, options: SIMD4<Float>
}

/// No device or shader is requested in Flat. Releasing the renderer
/// on tab changes drops the label textures, buffers and command queue.
@MainActor
final class GraphOrbitRenderer {
    enum Failure: Error { case unsupported, allocation }
    let device: MTLDevice
    let queue: MTLCommandQueue
    let canvas = CAMetalLayer()
    let painter: GraphAtlasPainter
    private let inflight = DispatchSemaphore(value: 2)
    private(set) var draws = 0
    var uploads: Int { painter.uploads }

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
        painter = try GraphAtlasPainter(device: gpu, queue: queue)
    }

    func resize(_ size: CGSize, scale: CGFloat) {
        canvas.contentsScale = scale
        let pixels = CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
        if canvas.drawableSize != pixels { canvas.drawableSize = pixels }
    }

    func render(_ camera: GraphUniforms) throws -> Bool {
        guard inflight.wait(timeout: .now()) == .success else { return false }
        guard let drawable = canvas.nextDrawable() else {
            inflight.signal()
            return false
        }
        guard let cmd = queue.makeCommandBuffer() else {
            inflight.signal()
            throw Failure.allocation
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        do {
            try painter.encode(camera, pass: pass, command: cmd)
        } catch {
            inflight.signal()
            throw error
        }
        cmd.addCompletedHandler { [inflight] _ in inflight.signal() }
        cmd.present(drawable)
        cmd.commit()
        draws += 1
        return true
    }
}
