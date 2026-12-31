import SwiftUI

/// Only the visible viewport gets a backing store, even at high magnification.
/// A nil zoom keeps the picture fitted as the window or display scale changes.
struct MediaTransform: Equatable {
    var zoom: CGFloat?
    var offset: CGSize = .zero

    func layout(pixels: CGSize, viewport canvas: CGSize, displayScale: CGFloat,
                sideInset: CGFloat = 0) -> MediaLayout? {
        guard [pixels.width, pixels.height, canvas.width, canvas.height, displayScale]
            .allSatisfy({ $0.isFinite && $0 > 0 }), sideInset >= 0, canvas.width > 2 * sideInset else { return nil }
        let viewport = CGRect(origin: .zero, size: canvas).insetBy(dx: sideInset, dy: 0)
        let fit = min(viewport.width / pixels.width, viewport.height / pixels.height) * displayScale
        // Limit automatic enlargement for tiny icons. The user can inspect
        // individual pixels at higher zoom or jump to 1:1 on a Retina screen.
        let fitted = min(4, fit)
        let minimum = min(fitted, 0.125)
        let scale = min(MediaLayout.maximum, max(minimum, zoom ?? fitted))
        let size = CGSize(width: pixels.width * scale / displayScale, height: pixels.height * scale / displayScale)
        guard [size.width, size.height, scale].allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        func origin(_ shift: CGFloat, _ room: CGFloat) -> CGFloat {
            let centered = room / 2
            guard room < 0 else { return centered }
            return max(room, min(0, centered + shift))
        }
        let point = CGPoint(x: viewport.minX + origin(offset.width, viewport.width - size.width),
                            y: origin(offset.height, viewport.height - size.height))
        return MediaLayout(viewport: viewport, rect: CGRect(origin: point, size: size),
                           minimum: minimum, zoom: scale)
    }
}

struct MediaLayout: Equatable {
    static let maximum: CGFloat = 16
    let viewport: CGRect
    let rect: CGRect
    let minimum: CGFloat
    let zoom: CGFloat
    var visibleImage: CGRect { viewport.intersection(rect) }
    var canPan: Bool { rect.width > viewport.width || rect.height > viewport.height }
    var percent: String { String(format: "%.0f%%", zoom * 100) }

    func pan(by move: CGSize) -> MediaTransform {
        MediaTransform(zoom: zoom, offset: CGSize(width: rect.midX - viewport.midX + move.width,
                                                 height: rect.midY - viewport.midY + move.height))
    }

    func magnify(to requested: CGFloat, at anchor: CGPoint? = nil) -> MediaTransform {
        let next = min(Self.maximum, max(minimum, requested))
        let center = CGPoint(x: viewport.midX, y: viewport.midY)
        let focus = anchor ?? center
        let ratio = next / zoom
        return MediaTransform(zoom: next, offset: CGSize(
            width: focus.x - center.x + (rect.midX - focus.x) * ratio,
            height: focus.y - center.y + (rect.midY - focus.y) * ratio
        ))
    }
}

/// Match AstraIconButton's keyboard behavior for the two text controls.
struct MediaViewerButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action, label: label)
            .focusable(enabled).astraKeyboardFocus()
            .onKeyPress(keys: [.space, .return], phases: .down) { press in
                guard enabled, press.modifiers.isEmpty else { return .ignored }
                action()
                return .handled
            }
    }
}

struct MediaViewport<Navigation: View>: View {
    let image: CGImage
    let name: String
    let identifier: String
    let close: (() -> Void)?
    @ViewBuilder let navigation: () -> Navigation

    @Environment(\.displayScale) private var displayScale
    @State private var transform = MediaTransform()

    var body: some View {
        // Keep the side margins inside the same native gesture surface as
        // the image. A drag can cross either edge without becoming a tap.
        let inset: CGFloat = 16
        GeometryReader { proxy in
            let size = CGSize(width: proxy.size.width, height: proxy.size.height - 48)
            let pixels = CGSize(width: image.width, height: image.height)
            if let layout = transform.layout(pixels: pixels, viewport: size, displayScale: displayScale,
                                             sideInset: inset) {
                VStack(spacing: 8) {
                    MediaCanvas(image: image, name: name, identifier: identifier, layout: layout,
                                close: close, transform: $transform)
                        .frame(width: size.width, height: size.height)
                    HStack(spacing: 6) {
                        navigation()
                        AstraIconButton("Zoom out", icon: "minus") {
                            transform = layout.magnify(to: layout.zoom / 1.5)
                        }
                        .disabled(layout.zoom <= layout.minimum)
                        .accessibilityIdentifier("media-viewer-zoom-out")
                        MediaViewerButton {
                            transform = layout.magnify(to: 1)
                        } label: {
                            Text(verbatim: layout.percent).font(.astra(.callout, weight: .medium))
                                .monospacedDigit().frame(width: 60, height: 28)
                                .contentShape(Rectangle())
                        }
                        .astraButtonStyle(.plain)
                        .help("Show actual size (100%)")
                        .accessibilityLabel("Actual size")
                        .accessibilityValue(Text(verbatim: layout.percent))
                        .accessibilityIdentifier("media-viewer-actual")
                        AstraIconButton("Zoom in", icon: "plus") {
                            transform = layout.magnify(to: layout.zoom * 1.5)
                        }
                        .disabled(layout.zoom >= MediaLayout.maximum)
                        .accessibilityIdentifier("media-viewer-zoom-in")
                        Divider().frame(height: 16)
                        AstraIconButton("Fit to window", icon: "maximize") { transform = MediaTransform() }
                            .disabled(transform.zoom == nil)
                            .accessibilityIdentifier("media-viewer-fit")
                    }
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .frame(height: 40)
                    .background(AstraStyle.base, in: Capsule())
                    .overlay(Capsule().strokeBorder(AstraStyle.line).clipShape(Capsule()).allowsHitTesting(false))
                }
            }
        }
        .padding(.vertical, inset)
    }
}

private struct MediaCanvas: NSViewRepresentable {
    let image: CGImage
    let name: String
    let identifier: String
    let layout: MediaLayout
    let close: (() -> Void)?
    @Binding var transform: MediaTransform

    func makeNSView(context: Context) -> MediaCanvasView { MediaCanvasView() }

    func updateNSView(_ view: MediaCanvasView, context: Context) {
        view.image = image
        view.geometry = layout
        view.onChange = { transform = $0 }
        view.onBackdrop = close
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.image)
        view.setAccessibilityEnabled(true)
        view.setAccessibilityIdentifier(identifier)
        view.setAccessibilityLabel(name)
        view.setAccessibilityValue(layout.percent)
        view.setAccessibilityHelp("Pinch to zoom. Drag or scroll to move around a zoomed image.")
    }
}

final class MediaCanvasView: NSView {
    var image: CGImage? { didSet { if oldValue !== image { needsDisplay = true } } }
    var geometry: MediaLayout? {
        didSet {
            guard oldValue != geometry else { return }
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }
    var onChange: ((MediaTransform) -> Void)?
    var onBackdrop: (() -> Void)?
    private var press: (point: CGPoint, layout: MediaLayout)?
    private var backdrop = false

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, let image, let geometry else { return }
        context.clip(to: geometry.viewport)
        context.interpolationQuality = geometry.zoom == 1 || geometry.zoom >= 3 ? .none : .high
        context.draw(image, in: geometry.rect)
    }

    override func resetCursorRects() {
        if let geometry, geometry.canPan {
            addCursorRect(geometry.visibleImage, cursor: .openHand)
        }
    }

    private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    override func mouseDown(with event: NSEvent) {
        guard let geometry else { return }
        let location = point(event)
        backdrop = !geometry.visibleImage.contains(location)
        press = backdrop ? nil : (location, geometry)
    }

    override func mouseDragged(with event: NSEvent) {
        backdrop = false
        guard let press, press.layout.canPan else { return }
        let location = point(event)
        onChange?(press.layout.pan(by: CGSize(width: location.x - press.point.x,
                                              height: location.y - press.point.y)))
    }

    override func mouseUp(with event: NSEvent) {
        defer { press = nil; backdrop = false }
        let location = point(event)
        if backdrop, bounds.contains(location), geometry?.visibleImage.contains(location) == false { onBackdrop?() }
    }

    override func scrollWheel(with event: NSEvent) {
        guard let geometry, geometry.canPan else { return }
        let factor: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 14
        onChange?(geometry.pan(by: CGSize(width: event.scrollingDeltaX * factor,
                                          height: -event.scrollingDeltaY * factor)))
    }

    override func magnify(with event: NSEvent) {
        guard let geometry else { return }
        onChange?(geometry.magnify(to: geometry.zoom * (1 + event.magnification), at: point(event)))
    }
}
