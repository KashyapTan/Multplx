import AppKit
import ImageIO
import QuartzCore
import SwiftUI

extension NativeAgent {
    // A reserved turn is starting before the provider assigns its ID.
    // Runtime timers can also project "busy", but have no provider turn.
    var hasActiveTurn: Bool {
        !paused && !archived && (state == "starting" ||
            (target.turnID?.isEmpty == false && (state == "busy" || state == "blocked")))
    }
}

struct ChatActivityIndicator: View {
    @Environment(\.colorScheme) private var colorScheme

    static func shouldShow(active: Bool, primaryVisible: Bool, reduceMotion: Bool) -> Bool {
        active && primaryVisible && !reduceMotion
    }

    var body: some View {
        ReservoirView(theme: colorScheme == .dark ? .dark : .light)
            .frame(width: ReservoirArtwork.pointSize.width, height: ReservoirArtwork.pointSize.height)
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Orchestrator is working")
            .accessibilityIdentifier("chat-activity")
    }
}

/// A named loading state that remains visible to VoiceOver and with Reduce Motion.
struct WorkspaceLoading: View {
    let label: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ label: String) { self.label = label }

    var body: some View {
        HStack(spacing: 10) {
            if !reduceMotion { ProgressView().controlSize(.small) }
            Text(label).font(.astra(size: 13)).foregroundStyle(AstraStyle.muted)
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityIdentifier("workspace-loading")
    }
}

enum ReservoirArtwork {
    enum Theme: String, CaseIterable { case dark, light }

    static let pointSize = CGSize(width: 56, height: 18)
    static let rasterScale: CGFloat = 2
    static let columns = 16
    static let rows = 18
    static let frameCount = columns * rows
    static let duration = Double(frameCount) / 60
    static let frameRects = (0...frameCount).map { frame in
        let tile = frame % frameCount
        // The PNG rows start at the top; the unflipped layer's unit rect starts at the bottom.
        let layerRow = rows - 1 - tile / columns
        return CGRect(x: Double(tile % columns) / Double(columns),
                      y: Double(layerRow) / Double(rows),
                      width: 1 / Double(columns), height: 1 / Double(rows))
    }

    static func image(theme: Theme, still: Bool) -> CGImage? {
        let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
        let name = theme.rawValue + (still ? "-still" : "")
        guard let url = bundle.url(forResource: name, withExtension: "png", subdirectory: "Reservoir"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        let size = still ? pointSize : CGSize(width: pointSize.width * CGFloat(columns),
                                               height: pointSize.height * CGFloat(rows))
        guard CGFloat(image.width) == size.width * rasterScale,
              CGFloat(image.height) == size.height * rasterScale else { return nil }
        return image
    }
}

@MainActor
final class ReservoirPlayback {
    enum Presentation: Equatable {
        case hidden
        case still(ReservoirArtwork.Theme)
        case animated(ReservoirArtwork.Theme)
    }

    static let animationKey = "reservoir-frames"
    let layer = CALayer()
    private let fallback = CAShapeLayer()
    private var presentation: Presentation = .hidden

    init() {
        let diameter: CGFloat = 8
        fallback.path = CGPath(ellipseIn: CGRect(x: (ReservoirArtwork.pointSize.width - diameter) / 2,
                                                 y: (ReservoirArtwork.pointSize.height - diameter) / 2,
                                                 width: diameter, height: diameter), transform: nil)
        fallback.isHidden = true
        layer.addSublayer(fallback)
        layer.contentsScale = ReservoirArtwork.rasterScale
        layer.contentsGravity = .resize
    }

    func show(_ newPresentation: Presentation) {
        guard presentation != newPresentation else { return }
        presentation = newPresentation

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        layer.removeAnimation(forKey: Self.animationKey)
        layer.contents = nil
        layer.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        fallback.isHidden = true
        switch newPresentation {
        case .hidden:
            break
        case .still(let theme):
            showStill(theme)
        case .animated(let theme):
            guard let image = ReservoirArtwork.image(theme: theme, still: false) else {
                showStill(theme)
                return
            }
            layer.contents = image
            layer.contentsRect = ReservoirArtwork.frameRects[0]
            // Core Animation changes which tile it composites. The app never drives frame updates.
            let frames = CAKeyframeAnimation(keyPath: "contentsRect")
            frames.values = ReservoirArtwork.frameRects.map(NSValue.init(rect:))
            frames.keyTimes = (0...ReservoirArtwork.frameCount).map {
                NSNumber(value: Double($0) / Double(ReservoirArtwork.frameCount))
            }
            frames.calculationMode = .discrete
            frames.duration = ReservoirArtwork.duration
            frames.repeatCount = .infinity
            layer.add(frames, forKey: Self.animationKey)
        }
    }

    private func showStill(_ theme: ReservoirArtwork.Theme) {
        if let image = ReservoirArtwork.image(theme: theme, still: true) {
            layer.contents = image
        } else {
            fallback.fillColor = CGColor(gray: theme == .dark ? 0.45 : 0.61, alpha: 1)
            fallback.isHidden = false
        }
    }
}

private struct ReservoirView: NSViewRepresentable {
    let theme: ReservoirArtwork.Theme
    var still = false

    func makeNSView(context: Context) -> ReservoirHostView { ReservoirHostView() }

    func updateNSView(_ view: ReservoirHostView, context: Context) {
        view.configure(theme: theme, still: still)
    }

    static func dismantleNSView(_ view: ReservoirHostView, coordinator: ()) {
        view.stop()
    }
}

private final class ReservoirHostView: NSView {
    private let playback = ReservoirPlayback()
    private var theme: ReservoirArtwork.Theme = .light
    private var configured = false
    private var still = false

    init() {
        super.init(frame: .zero)
        // Host the playback layer directly. AppKit can replace a layer-backed
        // view's backing layer when SwiftUI reparents it during a transition.
        layer = playback.layer
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init()") }

    func configure(theme: ReservoirArtwork.Theme, still: Bool) {
        self.still = still
        self.theme = theme
        configured = true
        updatePlayback()
    }

    override func layout() {
        super.layout()
        updatePlayback()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self)
        if let window {
            for event in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification,
                          NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
                center.addObserver(self, selector: #selector(visibilityChanged(_:)), name: event, object: window)
            }
            center.addObserver(self, selector: #selector(visibilityChanged(_:)),
                               name: NSApplication.didHideNotification, object: nil)
            center.addObserver(self, selector: #selector(visibilityChanged(_:)),
                               name: NSApplication.didUnhideNotification, object: nil)
        }
        updatePlayback()
    }

    override func viewDidHide() {
        super.viewDidHide()
        updatePlayback()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        updatePlayback()
    }

    func stop() {
        configured = false
        NotificationCenter.default.removeObserver(self)
        playback.show(.hidden)
    }

    @objc private func visibilityChanged(_ notification: Notification) {
        updatePlayback()
    }

    private func updatePlayback() {
        guard configured, let window, !window.isMiniaturized,
              !NSApplication.shared.isHidden, !isHiddenOrHasHiddenAncestor
        else {
            playback.show(.hidden)
            return
        }
        // The modal can lay out before its window reports visibility. Keep
        // the first frame on screen through occlusion and resume on reveal.
        let animate = !still && window.isVisible && window.occlusionState.contains(.visible)
        playback.show(animate ? .animated(theme) : .still(theme))
    }
}
