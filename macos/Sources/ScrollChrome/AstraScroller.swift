import AppKit

/// AppKit still owns tiling, knob geometry, hit testing, tracking and accessibility.
/// Deliberately use non-overlay metrics: the entire hit target stays outside the clip
/// view, including when the system prefers transient indicators.
package final class AstraScroller: NSScroller {
    package override class func scrollerWidth(for controlSize: NSControl.ControlSize,
                                               scrollerStyle: NSScroller.Style) -> CGFloat { 12 }

    package override var isOpaque: Bool { false }
    package override var wantsUpdateLayer: Bool { true }

    private let thumb = CALayer()
    private let horizontal: Bool
    private var hovering = false
    private var tracking = false
    private var expanded: Bool { hovering || tracking }

    package init(horizontal: Bool = false) {
        self.horizontal = horizontal
        super.init(frame: NSRect(x: 0, y: 0, width: horizontal ? 100 : 12, height: horizontal ? 12 : 100))
        wantsLayer = true
        layer?.addSublayer(thumb)
        let options: NSTrackingArea.Options = [.activeInActiveApp, .inVisibleRect,
                                                .mouseEnteredAndExited, .enabledDuringMouseDrag]
        addTrackingArea(NSTrackingArea(rect: .zero, options: options, owner: self))
        NotificationCenter.default.addObserver(self, selector: #selector(preferencesChanged),
                                               name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(preferencesChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { nil }

    @objc private func preferencesChanged(_ note: Notification) {
        needsDisplay = true
    }

    package override func mouseEntered(with event: NSEvent) {
        hovering = true
        needsDisplay = true
    }

    package override func mouseExited(with event: NSEvent) {
        hovering = false
        needsDisplay = true
    }

    package override func trackKnob(with event: NSEvent) {
        tracking = true
        needsDisplay = true
        defer {
            tracking = false
            needsDisplay = true
        }
        super.trackKnob(with: event)
    }

    package override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    package override func updateLayer() {
        let knob = rect(for: .knob).intersection(bounds)
        guard isEnabled, knobProportion < 1, !knob.isEmpty else {
            thumb.isHidden = true
            return
        }
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let motion = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let thickness = min(expanded ? 6 : (contrast ? 3 : 2), horizontal ? knob.height : knob.width)
        let frame = horizontal
            ? CGRect(x: knob.minX, y: bounds.midY - thickness / 2, width: knob.width, height: thickness)
            : CGRect(x: bounds.midX - thickness / 2, y: knob.minY, width: thickness, height: knob.height)
        let old = thumb.frame
        let changed = horizontal ? old.height != frame.height : old.width != frame.width
        let moved = horizontal ? old.minX != frame.minX : old.minY != frame.minY
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if changed, motion, !thumb.isHidden, !old.isEmpty {
            let animation = CABasicAnimation(keyPath: "bounds")
            animation.fromValue = thumb.presentation()?.bounds ?? thumb.bounds
            animation.duration = 0.12
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            thumb.add(animation, forKey: "width")
        }
        thumb.frame = frame
        thumb.cornerRadius = thickness / 2
        thumb.backgroundColor = NSColor.labelColor.cgColor
        thumb.isHidden = false
        let transient = NSScroller.preferredScrollerStyle == .overlay && !expanded
        let opacity: Float = contrast ? 1 : expanded ? 0.68 : 0.4
        thumb.opacity = transient ? 0 : opacity
        if !transient {
            thumb.removeAnimation(forKey: "fade")
        } else if moved || changed {
            // A single compositor animation, with no clock or per-scroll timers.
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [opacity, opacity, 0]
            fade.keyTimes = [0, 0.8, 1]
            fade.calculationMode = motion ? .linear : .discrete
            fade.duration = 1.2
            thumb.add(fade, forKey: "fade")
        }
    }
}
