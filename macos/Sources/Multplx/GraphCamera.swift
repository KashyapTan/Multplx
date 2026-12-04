import CoreGraphics

struct GraphCamera: Equatable {
    static let maximumScale: CGFloat = 2.25
    var scale: CGFloat = 1
    var offset = CGPoint.zero

    init(scale: CGFloat = 1, offset: CGPoint = .zero) {
        self.scale = scale
        self.offset = offset
    }

    init(centeredOn point: CGPoint, scale: CGFloat, in viewport: CGSize) {
        self.init(scale: scale, offset: CGPoint(
            x: viewport.width / 2 - point.x * scale,
            y: viewport.height / 2 - point.y * scale
        ))
    }

    static func fit(_ bounds: CGRect, in viewport: CGSize) -> GraphCamera {
        let horizontal = max(1, viewport.width - 120) / bounds.width
        let vertical = max(1, viewport.height - 144) / bounds.height
        let scale = min(1, horizontal, vertical)
        return GraphCamera(centeredOn: CGPoint(x: bounds.midX, y: bounds.midY), scale: scale, in: viewport)
    }

    func viewportPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x * scale + offset.x, y: point.y * scale + offset.y)
    }

    func graphPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - offset.x) / scale, y: (point.y - offset.y) / scale)
    }

    func visibleRect(in viewport: CGSize) -> CGRect {
        CGRect(origin: graphPoint(.zero), size: CGSize(width: viewport.width / scale, height: viewport.height / scale))
    }

    mutating func pan(by delta: CGSize) {
        offset.x += delta.width
        offset.y += delta.height
    }

    mutating func zoom(by factor: CGFloat, around point: CGPoint, minimumScale: CGFloat) {
        guard factor.isFinite, factor > 0 else { return }
        let anchor = graphPoint(point)
        scale = max(minimumScale, min(Self.maximumScale, scale * factor))
        offset = CGPoint(x: point.x - anchor.x * scale, y: point.y - anchor.y * scale)
    }
}
