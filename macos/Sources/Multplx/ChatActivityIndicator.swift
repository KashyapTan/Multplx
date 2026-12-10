import MetalKit
import SwiftUI

struct ChatActivityIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if let resources = ActivityRibbonRenderer.resources {
                ActivityRibbonView(resources: resources, dark: colorScheme == .dark,
                                   animated: !reduceMotion && scenePhase == .active)
            } else {
                Image(systemName: "infinity")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 68, height: 34)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Orchestrator is working")
        .accessibilityIdentifier("chat-activity")
    }
}

private struct ActivityRibbonView: NSViewRepresentable {
    let resources: ActivityRibbonRenderer.Resources
    let dark: Bool
    let animated: Bool

    func makeCoordinator() -> ActivityRibbonRenderer { ActivityRibbonRenderer(resources: resources) }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: resources.device)
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        view.sampleCount = resources.sampleCount
        view.clearColor = MTLClearColorMake(0, 0, 0, 0)
        view.layer?.isOpaque = false
        view.preferredFramesPerSecond = 30
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        let renderer = context.coordinator
        let paused = !animated
        guard renderer.dark != dark || renderer.animated != animated || view.isPaused != paused else { return }
        renderer.dark = dark
        renderer.animated = animated
        view.isPaused = paused
        view.enableSetNeedsDisplay = paused
        if paused { view.needsDisplay = true }
    }

    static func dismantleNSView(_ view: MTKView, coordinator: ActivityRibbonRenderer) {
        view.isPaused = true
        view.delegate = nil
    }
}

private final class ActivityRibbonRenderer: NSObject, MTKViewDelegate {
    struct Resources {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let pipeline: MTLRenderPipelineState
        let depth: MTLDepthStencilState
        let indices: MTLBuffer
        let indexCount: Int
        let sampleCount: Int

        init?() {
            guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
                  let library = try? device.makeLibrary(source: ActivityRibbonRenderer.shader, options: nil) else { return nil }
            let sampleCount = device.supportsTextureSampleCount(4) ? 4 : 1
            let render = MTLRenderPipelineDescriptor()
            render.vertexFunction = library.makeFunction(name: "ribbonVertex")
            render.fragmentFunction = library.makeFunction(name: "ribbonFragment")
            render.colorAttachments[0].pixelFormat = .bgra8Unorm
            render.depthAttachmentPixelFormat = .depth32Float
            render.rasterSampleCount = sampleCount
            let depthDescriptor = MTLDepthStencilDescriptor()
            depthDescriptor.depthCompareFunction = .less
            depthDescriptor.isDepthWriteEnabled = true
            let topology = ActivityRibbonRenderer.meshIndices()
            guard let pipeline = try? device.makeRenderPipelineState(descriptor: render),
                  let depth = device.makeDepthStencilState(descriptor: depthDescriptor),
                  let indices = device.makeBuffer(bytes: topology, length: topology.count * MemoryLayout<UInt16>.stride)
            else { return nil }
            self.device = device
            self.queue = queue
            self.pipeline = pipeline
            self.depth = depth
            self.indices = indices
            indexCount = topology.count
            self.sampleCount = sampleCount
        }
    }

    private static let rings = 84
    private static let sides = 16
    static let resources = Resources()

    private let resources: Resources
    private let start = CACurrentMediaTime()
    var dark = false
    var animated = false

    init(resources: Resources) { self.resources = resources }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let command = resources.queue.makeCommandBuffer(), let encoder = command.makeRenderCommandEncoder(descriptor: pass)
        else { return }
        let time = animated ? (CACurrentMediaTime() - start).truncatingRemainder(dividingBy: 6) : 0
        var uniforms = SIMD2<Float>(Float(time * .pi / 3), dark ? 1 : 0)
        encoder.setRenderPipelineState(resources.pipeline)
        encoder.setDepthStencilState(resources.depth)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout.size(ofValue: uniforms), index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout.size(ofValue: uniforms), index: 0)
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: resources.indexCount, indexType: .uint16,
                                     indexBuffer: resources.indices, indexBufferOffset: 0)
        encoder.endEncoding()
        command.present(drawable)
        command.commit()
    }

    private static func meshIndices() -> [UInt16] {
        var indices: [UInt16] = []
        for ring in 0..<rings {
            let current = ring * sides
            let next = (ring + 1) % rings * sides
            for side in 0..<sides {
                let adjacent = (side + 1) % sides
                indices += [UInt16(current + side), UInt16(current + adjacent), UInt16(next + side),
                            UInt16(next + side), UInt16(current + adjacent), UInt16(next + adjacent)]
            }
        }
        return indices
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct RibbonVertex {
        float4 position [[position]];
        float3 normal;
    };

    // The curve passes through the center twice at different depths.
    float3 ribbonSurface(float t, float section, float phase) {
        float3 center = float3(1.23 * sin(t),
                               0.53 * sin(2 * t) + 0.11 * sin(t - phase),
                               0.33 * cos(t) + 0.14 * sin(2 * t + phase));
        float3 tangent = normalize(float3(1.23 * cos(t),
                                          1.06 * cos(2 * t) + 0.11 * cos(t - phase),
                                          -0.33 * sin(t) + 0.28 * cos(2 * t + phase)));
        float3 side = normalize(float3(-tangent.y, tangent.x, 0));
        float3 up = cross(tangent, side);
        float twist = t + 0.70 * sin(2 * t - phase) + 0.18 * sin(phase);
        float3 across = cos(twist) * side + sin(twist) * up;
        float3 through = cross(tangent, across);
        float width = 0.17 + 0.037 * cos(2 * t - phase);
        float2 edge = float2(cos(section), sin(section));
        // Rounded edges carry highlights around the thickness of the ribbon.
        edge = sign(edge) * sqrt(abs(edge));
        return center + across * width * edge.x + through * 0.043 * edge.y;
    }

    float3 tilt(float3 p, float phase) {
        float yaw = 0.19 + 0.17 * sin(phase);
        float pitch = 0.15 + 0.13 * cos(phase);
        float roll = -0.18 + 0.08 * sin(phase);
        p.xz = float2(cos(yaw) * p.x + sin(yaw) * p.z, -sin(yaw) * p.x + cos(yaw) * p.z);
        p.yz = float2(cos(pitch) * p.y - sin(pitch) * p.z, sin(pitch) * p.y + cos(pitch) * p.z);
        p.xy = float2(cos(roll) * p.x - sin(roll) * p.y, sin(roll) * p.x + cos(roll) * p.y);
        return p;
    }

    vertex RibbonVertex ribbonVertex(uint id [[vertex_id]], constant float2 &uniforms [[buffer(0)]]) {
        constexpr uint sides = \(sides);
        constexpr uint rings = \(rings);
        float t = float(id / sides) * 2 * M_PI_F / float(rings);
        float section = float(id % sides) * 2 * M_PI_F / float(sides);
        float phase = uniforms.x;
        float3 point = tilt(ribbonSurface(t, section, phase), phase);
        float3 dt = ribbonSurface(t + 0.006, section, phase) - ribbonSurface(t - 0.006, section, phase);
        float3 ds = ribbonSurface(t, section + 0.075, phase) - ribbonSurface(t, section - 0.075, phase);
        float3 normal = tilt(normalize(cross(ds, dt)), phase);
        return {float4(point.x * 0.59, point.y * 1.18, 0.5 - point.z * 0.32, 1), normal};
    }

    fragment half4 ribbonFragment(RibbonVertex input [[stage_in]], constant float2 &uniforms [[buffer(0)]]) {
        float3 n = normalize(input.normal);
        float3 key = normalize(float3(-0.55, 0.65, 0.7));
        float3 fill = normalize(float3(0.8, -0.4, 0.45));
        float3 eye = float3(0, 0, 1);
        float broad = max(dot(n, key), 0.0);
        float softbox = pow(max(dot(n, normalize(key + eye)), 0.0), 17);
        float bounce = pow(max(dot(n, normalize(fill + eye)), 0.0), 7);
        float silver = 0.16 + 0.30 * broad + 0.30 * softbox + 0.15 * bounce;
        float value = mix(0.09 + silver * 0.83, 0.20 + silver * 0.94, uniforms.y);
        return half4(half3(value), 1);
    }
    """
}
