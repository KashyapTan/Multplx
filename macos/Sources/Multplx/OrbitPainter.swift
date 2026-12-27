import AppKit
import Accelerate
import simd

struct OrbitNoise {
    private var seed: UInt32
    init(_ seed: UInt32) { self.seed = seed }
    mutating func next() -> Double {
        seed = seed &* 1664525 &+ 1013904223
        return Double(seed) / 4294967296
    }
}

@MainActor
enum OrbitPainter {
    typealias Point = OrbitScene.Point

    // Precompute the luminous rim and the two distorted images of the dust
    // plane. The event horizon itself is opaque, even against bright stars.
    static let horizon: NSImage = {
        let unit = 72
        let w = unit * 6, h = unit * 4
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        var noise = OrbitNoise(18)
        for j in 0..<h {
            let y = Double(j) / Double(unit) - 2
            for i in 0..<w {
                let x = Double(i) / Double(unit) - 3
                let r = hypot(x, y), a = atan2(y, x), outside = max(0, r - 1)
                let offset = (j * w + i) * 4
                if r < 0.977 {
                    pixels[offset + 3] = 255
                    continue
                }
                let lum = 0.16 * exp(-outside * 2.15) + 0.29 * exp(-outside * 10) + 0.82 * exp(-abs(r - 1.005) * 77)
                let shoulder = exp(-(y + 0.08) * (y + 0.08) * 8) * (0.95 - 0.18 * x)
                let bend = sqrt(max(0, 1 - x * x * 0.81))
                let upper = abs(y + 0.021 + 0.153 * exp(-(x + 0.14) * (x + 0.14) * 0.91) + 0.855 * bend)
                let lower = abs(y - 0.082 - 0.068 * cos(x * 2.55) + 0.013 * sin(3.2 * x))
                let flare = (0.42 * exp(-upper * 25) + 0.22 * exp(-upper * 10)) * exp(-x * x * 0.45)
                let blade = exp(-lower * 79) * 0.78 + 0.41 * exp(-lower * 19) + 0.21 * exp(-lower * 6)
                let attenuated = blade * max(0.34, min(1.5, 1.08 - 0.22 * x)) * exp(-(x - 0.2) * (x - 0.2) * 0.256)
                let dust = 0.75 + 0.12 * sin(y * 195 + x * x * 3 + sin(41 * y) + x * 5) + 0.13 * noise.next()
                let rim = lum * (0.83 - 0.31 * sin(a) + 0.023 * cos(11 * a)) + 0.35 * exp(-abs(r - 1.06) * 38) * shoulder
                let fade = min(1, (3 - abs(x)) * 1.55) * min(1, (2 - abs(y)) * 2)
                let intensity = min(1, (rim + flare + attenuated * dust) * min(1, (r - 0.974) * 64))
                let value = UInt8(max(0, intensity) * fade * 255)
                for channel in 0..<4 { pixels[offset + channel] = value }
            }
        }
        let size = CGSize(width: w, height: h)
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: 4 * w, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return NSImage(size: size) }
        return NSImage(cgImage: image, size: size)
    }()

    /// Split each segment at the silhouettes it crosses. This avoids allocating
    /// a transparent scratch layer the size of the entire zoomed workspace.
    static func links(_ context: CGContext, scene: OrbitScene, points: [OrbitScene.Projection], focus: Int?,
                      dark: Bool = true, increasedContrast: Bool = false) {
        guard points.count > 1 else { return }
        let path = focus.map { scene.path(to: $0) } ?? []
        // Quiet the whole tree equally. A focused chain and its arrows
        // remain strong, and Increase Contrast retains a distinct path.
        let normal: CGFloat = increasedContrast ? 0.53 : (points.count > 31 ? 0.10 : 0.155)
        let background: CGFloat = increasedContrast ? 0.16 : 0.035
        let gaps = points.enumerated().map { i, p in p.radius * (focus == i ? 1.27 : 1.12) + 1.25 }
        let lines = CGMutablePath(), highlights = CGMutablePath(), arrows = CGMutablePath()
        var cuts: [(Double, Double)] = []
        for (i, body) in scene.bodies.enumerated() {
            guard let parent = body.parent else { continue }
            let source = points[parent].center, target = points[i].center
            let delta = target - source
            let distance = length(delta)
            var start = gaps[parent]
            let end = distance - gaps[i]
            guard start < end else { continue }
            let direction = delta / distance
            let low = simd_min(source, target), high = simd_max(source, target)
            cuts.removeAll(keepingCapacity: true)
            for j in points.indices where j != i && j != parent {
                let p = points[j].center, r = gaps[j]
                if p.x + r < low.x || p.x - r > high.x || p.y + r < low.y || p.y - r > high.y { continue }
                let offset = p - source
                let center = dot(offset, direction)
                let halfSquared = r * r - (length_squared(offset) - center * center)
                guard halfSquared > 0 else { continue }
                let half = sqrt(halfSquared)
                if center + half > start && center - half < end {
                    cuts.append((center - half, center + half))
                }
            }
            let active = path.contains(i) || parent == focus
            let stroke = active ? highlights : lines
            let arrow = start + 0.64 * (end - start)
            if active && end - start > 6 && !cuts.contains(where: { $0.0 < arrow + 3 && $0.1 > arrow - 3 }) {
                let mid = source + direction * arrow
                let wing = Point(direction.y, -direction.x) * 3
                arrows.move(to: (mid + direction * 3).cg)
                arrows.addLine(to: (mid - direction * 3 + wing).cg)
                arrows.addLine(to: (mid - direction * 3 - wing).cg)
                arrows.closeSubpath()
            }
            cuts.sort { $0.0 < $1.0 }
            for cut in cuts {
                if start < cut.0 {
                    stroke.move(to: (source + direction * start).cg)
                    stroke.addLine(to: (source + direction * cut.0).cg)
                }
                start = max(start, cut.1)
            }
            if start < end {
                stroke.move(to: (source + direction * start).cg)
                stroke.addLine(to: (source + direction * end).cg)
            }
        }
        context.saveGState()
        context.setStrokeColor(gray: dark ? 0.94 : 0.06, alpha: focus == nil ? normal : background)
        context.setLineWidth(0.76)
        context.addPath(lines)
        context.strokePath()
        if focus != nil {
            context.setStrokeColor(gray: dark ? 0.94 : 0.06, alpha: 0.74)
            context.setLineWidth(1.14)
            context.addPath(highlights)
            context.strokePath()
            context.setFillColor(gray: dark ? 0.94 : 0.06, alpha: 1)
            context.addPath(arrows)
            context.fillPath()
        }
        context.restoreGState()
    }

    /// Choose the source by physical pixel footprint, including workspace
    /// magnification. The thumbnail is a filtered 96px render of the same pose.
    private static func pixelScale(_ transform: CGAffineTransform) -> Double {
        max(hypot(transform.a, transform.b), hypot(transform.c, transform.d))
    }

    static func needsFullResolution(diameter: Double, transform: CGAffineTransform) -> Bool {
        diameter * pixelScale(transform) > 96
    }

    static func centerImage(radius: Double, transform: CGAffineTransform) -> NSImage {
        OrbitCatalog.horizonImage(radius: radius, pixelScale: pixelScale(transform)) ?? horizon
    }

    /// Preserve the nominal black-hole radius for either 6r or 8r artwork.
    static func centerRect(radius: Double, image: NSImage) -> CGRect {
        let halfWidth = 2 * radius * image.size.width / image.size.height
        return CGRect(x: -halfWidth, y: -2 * radius, width: 2 * halfWidth, height: 4 * radius)
    }

    // A small set of high-quality filtered levels avoids resampling the full
    // master for every fractional change of depth. NSCache can evict on pressure.
    private static let textures: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()

    // During a gesture, a single step can cross the 96px threshold for
    // dozens of models. Only substitute the same pose and only near that
    // threshold. Anything already cached always renders at full quality.
    @MainActor final class Refinement {
        private var available = 2
        private(set) var pending: [(index: Int, angle: Int)] = []

        func deferIfNeeded(index: Int, angle: Int) -> Bool {
            if available > 0 { available -= 1; return false }
            pending.append((index, angle))
            return true
        }

        func prepare() async throws {
            var deadline = CACurrentMediaTime() + 0.003
            for item in pending {
                try Task.checkCancellation()
                _ = OrbitPainter.texture(index: item.index, angle: item.angle, pixels: 148)
                if CACurrentMediaTime() >= deadline {
                    try await Task.sleep(for: .milliseconds(5))
                    deadline = CACurrentMediaTime() + 0.003
                }
            }
        }
    }

    static func texture(index: Int, angle: Int, pixels: Double, center: NSImage? = nil,
                        refinement: Refinement? = nil, cache: NSCache<NSString, CGImage>? = nil) -> CGImage? {
        let cache = cache ?? textures
        let width: Int
        let key: NSString
        if let center {
            width = pixels <= 160 ? 180 : pixels <= 320 ? 360 : pixels <= 640 ? 720 : pixels <= 1280 ? 1440 : 2880
            key = "center-\(ObjectIdentifier(center))-\(width)" as NSString
        } else {
            guard index > 0 else { return nil }
            if needsFullResolution(diameter: pixels, transform: .identity) {
                width = pixels <= 160 ? 176 : pixels <= 240 ? 256 : 400
            } else {
                width = pixels <= 24 ? 28 : pixels <= 36 ? 40 : pixels <= 54 ? 60 : 96
            }
            key = "\(index)-\(angle)-\(width)" as NSString
        }
        if let cached = cache.object(forKey: key) { return cached }
        if center == nil, width > 96, pixels <= 148,
           refinement?.deferIfNeeded(index: index, angle: angle) == true {
            return texture(index: index, angle: angle, pixels: 96, cache: cache)
        }
        let image = center ?? OrbitCatalog.image(index: index, angle: angle, large: width > 96)
        guard let source = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let w = min(width, source.width), h = w * source.height / source.width
        let format = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let bitmap = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: format) else { return source }
        bitmap.interpolationQuality = .high
        bitmap.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
        let result = bitmap.makeImage() ?? source
        cache.setObject(result, forKey: key, cost: result.height * result.bytesPerRow)
        return result
    }

    // Workers advance by a fraction of a pixel per refresh. Core Graphics
    // can quantize this final transform differently in different contexts.
    // Filter the original Survey miniature into the exact device footprint
    // with Lanczos, then composite that tile without a second interpolation.
    private static func sample(_ context: CGContext, source: CGImage, rect: CGRect,
                               light: Light?) -> (CGImage, CGRect)? {
        let box = rect.applying(context.ctm).integral
        guard box.width > 0, box.height > 0, box.width <= 512, box.height <= 512,
              source.bitsPerPixel == 32, source.bitsPerComponent == 8,
              source.alphaInfo == .premultipliedFirst,
              source.bitmapInfo.contains(.byteOrder32Little), let data = source.dataProvider?.data,
              CFDataGetLength(data) >= source.bytesPerRow * source.height,
              let bytes = CFDataGetBytePtr(data),
              let bitmap = CGContext(data: nil, width: Int(box.width), height: Int(box.height),
                                     bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: source.bitmapInfo.rawValue), let output = bitmap.data else { return nil }
        var input = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: bytes), height: vImagePixelCount(source.height),
                                  width: vImagePixelCount(source.width), rowBytes: source.bytesPerRow)
        var result = vImage_Buffer(data: output, height: vImagePixelCount(bitmap.height),
                                   width: vImagePixelCount(bitmap.width), rowBytes: bitmap.bytesPerRow)
        var transform = context.ctm.translatedBy(x: rect.minX, y: rect.minY)
            .scaledBy(x: rect.width / CGFloat(source.width), y: rect.height / CGFloat(source.height))
        transform.tx -= box.minX
        transform.ty -= box.minY
        var matrix = vImage_CGAffineTransform(a: transform.a, b: transform.b, c: transform.c, d: transform.d,
                                             tx: transform.tx, ty: transform.ty)
        let back: [UInt8] = [0, 0, 0, 0]
        let flags = vImage_Flags(kvImageBackgroundColorFill | kvImageDoNotTile)
        let error = withExtendedLifetime(data) {
            vImageAffineWarpCG_ARGB8888(&input, &result, nil, &matrix, back, flags)
        }
        // The texture is premultiplied BGRA. Clamp any Lanczos overshoot
        // before blending the filtered edge over the star field.
        var clipped = result
        guard error == kvImageNoError,
              vImageClipToAlpha_RGBA8888(&result, &clipped, vImage_Flags(kvImageDoNotTile)) == kvImageNoError else { return nil }
        // The filtered sprite already has its final alpha. Use it directly
        // instead of building and clipping to another copy of the mask.
        light?.draw(bitmap, offset: box.minX)
        guard let image = bitmap.makeImage() else { return nil }
        return (image, box)
    }

    // A single soft band with transparent ends. Fade out before wrapping
    // even when the camera rolls a long appendage past the nominal diameter.
    static let lightPeriod = 2.4
    @MainActor private struct Light {
        private static let gradient = CGGradient(
            colorSpace: CGColorSpaceCreateDeviceGray(),
            colorComponents: [1, 0, 1, 0.03, 1, 0.13, 1, 0.30, 1, 0.42, 1, 0.30, 1, 0.13, 1, 0.03, 1, 0],
            locations: nil, count: 9
        )
        let x, halfWidth, opacity: Double

        init(seconds: Double, center: Double, diameter: Double) {
            let phase = seconds.truncatingRemainder(dividingBy: lightPeriod) / lightPeriod
            halfWidth = 0.4 * diameter
            x = center + (phase - 0.5) * (diameter + 2 * halfWidth)
            let fade = min(1, 8 * min(phase, 1 - phase))
            opacity = fade * fade * (3 - 2 * fade)
        }

        func draw(_ context: CGContext, offset: Double = 0) {
            guard opacity > 0, let gradient = Self.gradient else { return }
            // Stay horizontal in display space even as the camera rolls.
            let start = context.convertToUserSpace(CGPoint(x: x - offset - halfWidth, y: 0))
            let end = context.convertToUserSpace(CGPoint(x: x - offset + halfWidth, y: 0))
            context.setBlendMode(.sourceAtop)
            if opacity < 1 { context.setAlpha(opacity) }
            context.drawLinearGradient(gradient, start: start, end: end, options: [])
        }
    }

    static func sprite(_ context: CGContext, point: OrbitScene.Projection, index: Int, camera: OrbitCamera,
                       highlighted: Bool, question: Bool, refinement: Refinement? = nil,
                       turn: OrbitTurn.Frame? = nil, dark: Bool = true, staticTurn: Bool = false,
                       lightTime: Double? = nil) {
        let r = point.radius
        context.saveGState()
        context.translateBy(x: point.center.x, y: point.center.y)
        let scale = pixelScale(context.ctm)
        let source: CGImage?
        let rect: CGRect
        if index == 0 {
            context.rotate(by: camera.roll)
            if let turn = turn ?? OrbitCatalog.restingTurn(dark: dark) {
                rect = CGRect(x: -4 * r, y: -2.5 * r, width: 8 * r, height: 5 * r)
                source = turn.image
            } else {
                context.rotate(by: -0.235)
                let center = centerImage(radius: r, transform: context.ctm)
                rect = centerRect(radius: r, image: center)
                source = texture(index: 0, angle: 0, pixels: rect.width * scale, center: center)
            }
        } else {
            context.rotate(by: camera.roll + camera.pitch * 0.24)
            rect = Point.zero.square(r * 1.26 * (highlighted ? 1.17 : 1))
            source = texture(index: index, angle: camera.angle, pixels: rect.width * scale, refinement: refinement)
        }
        if let source {
            context.interpolationQuality = .low
            context.scaleBy(x: 1, y: -1)
            let image: CGImage
            let target: CGRect
            var pendingLight = lightTime.map {
                Light(seconds: $0, center: context.convertToDeviceSpace(CGPoint.zero).x, diameter: rect.width * scale)
            }
            if index != 0, let sample = sample(context, source: source, rect: rect, light: dark ? pendingLight : nil) {
                if dark { pendingLight = nil }
                context.concatenate(context.ctm.inverted())
                context.interpolationQuality = .none
                (image, target) = sample
            } else { (image, target) = (source, rect) }
            context.draw(image, in: target)
            if index == 0 && staticTurn {
                // Strengthen the existing particle silhouette while it is
                // stationary. The active cue must contrast on either palette.
                context.setBlendMode(dark ? .screen : .multiply)
                context.draw(source, in: rect)
                context.draw(source, in: rect)
            }
            if index > 0 && (!dark || pendingLight != nil) {
                context.clip(to: target, mask: image)
                if !dark {
                    context.setBlendMode(.difference)
                    context.setFillColor(gray: 0.98, alpha: 1)
                    context.fill(target)
                }
                // In light appearance reuse the inversion mask after recoloring.
                pendingLight?.draw(context)
            }
        } else {
            context.setFillColor(gray: 0.65, alpha: 1)
            context.fillEllipse(in: Point.zero.square(r))
        }
        context.restoreGState()
        if question {
            let diameter = point.badgeDiameter
            context.setFillColor(gray: dark ? 0.94 : 0.06, alpha: 1)
            context.fillEllipse(in: point.badge.square(diameter / 2))
            let badge = NSAttributedString(string: "?", attributes: [
                .foregroundColor: dark ? NSColor.black : NSColor.white, .font: NSFont.astra(ofSize: diameter * 0.72, weight: .bold)
            ])
            badge.draw(at: (point.badge - Point(badge.size().width, badge.size().height) / 2).cg)
        }
    }

    static func peek(_ point: OrbitScene.Projection, in size: CGSize, title: String, detail: String, parent: String?) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let labels = [title, detail, parent.map { "Reports to \($0)" }].compactMap { $0 }.enumerated().map { i, text in
            NSAttributedString(string: text.replacingOccurrences(of: "\n", with: " "), attributes: [
                .font: NSFont.astra(ofSize: i == 0 ? 12 : 11, weight: i == 0 ? .semibold : .regular),
                .foregroundColor: NSColor(white: i == 0 ? 0.96 : 0.75, alpha: 1), .paragraphStyle: style
            ])
        }
        let width = min(size.width - 8, 245, (labels.map { ceil($0.size().width) }.max() ?? 0) + 24)
        let height = Double(labels.count) * 17 + 14
        let rawY = point.center.y + (point.center.y < size.height / 2 ? point.radius + 9 : -height - point.radius - 9)
        let x = min(max(4, point.center.x - width / 2), size.width - width - 4)
        let y = min(max(4, rawY), size.height - height - 4)
        let box = NSBezierPath(roundedRect: CGRect(x: x, y: y, width: width, height: height), xRadius: 10, yRadius: 10)
        NSColor(white: 0.085, alpha: 0.95).setFill()
        box.fill()
        NSColor(white: 1, alpha: 0.12).setStroke()
        box.stroke()
        for (i, label) in labels.enumerated() {
            label.draw(in: CGRect(x: x + 12, y: y + 8 + Double(i) * 17, width: width - 24, height: 17))
        }
    }
}

extension SIMD2 where Scalar == Double {
    var cg: CGPoint { CGPoint(x: x, y: y) }
    func square(_ radius: Double) -> CGRect {
        CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
    }
}
