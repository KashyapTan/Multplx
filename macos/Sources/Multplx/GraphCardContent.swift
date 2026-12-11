import AppKit

/// The flat view and the 3D texture use the same visible information. Stable
/// values also let Metal update just the changed card on snapshot refresh.
struct GraphCardContent: Equatable {
    let title: String
    let subtitle: String
    let status: String
    let detail: String
    let icon: String
    let statusIcon: String
    let root: Bool
    let historical: Bool
    let collapsed: Bool

    init(_ node: GraphNode, placement: GraphLayout.Placement) {
        root = node.isRoot
        historical = node.isHistorical
        title = node.title
        subtitle = node.subtitle
        status = node.statusLabel
        collapsed = placement.collapsedDescendants > 0
        if collapsed {
            detail = "\(placement.collapsedDescendants) folded"
        } else if placement.hiddenHistory > 0 {
            detail = "+\(placement.hiddenHistory) history"
        } else if root {
            detail = "\(placement.visibleChildren) direct"
        } else {
            detail = node.task?.taskID ?? node.native?.childID ?? ""
        }
        icon = node.graphIcon
        statusIcon = node.graphStatusIcon
    }

    @MainActor func rasterize(in context: CGContext, dark: Bool) {
        let width = root ? 242.0 : 222.0
        let inset = (242.0 - width) / 2
        let ink = NSColor(white: dark ? 0.95 : 0.09, alpha: 1)
        let muted = NSColor(white: dark ? 0.68 : 0.4, alpha: 1)
        let base = NSColor(white: dark ? (root ? 0.19 : 0.145) : 1, alpha: 1)
        let line = ink.withAlphaComponent(0.12)
        let scale = CGFloat(context.width) / 242
        NSGraphicsContext.saveGraphicsState()
        context.saveGState()
        defer {
            context.restoreGState()
            NSGraphicsContext.restoreGraphicsState()
        }
        context.translateBy(x: 0, y: CGFloat(context.height))
        context.scaleBy(x: scale, y: -scale)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        base.setFill()
        CGRect(x: 0, y: 0, width: 242, height: 104).fill()
        context.translateBy(x: inset, y: 0)
        func label(_ string: String, _ rect: CGRect, size: CGFloat = 12, bold: Bool = false, trailing: Bool = false) {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            style.alignment = trailing ? .right : .left
            let attributes: [NSAttributedString.Key: Any] = [
                .paragraphStyle: style, .foregroundColor: bold ? ink : muted,
                .font: NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular),
            ]
            (string as NSString).draw(in: rect, withAttributes: attributes)
        }
        func glyph(_ name: String, _ rect: CGRect, _ color: NSColor) {
            guard let image = AstraResources.image("Icons/\(name).svg") else { return }
            var size = CGRect(origin: .zero, size: CGSize(width: rect.width * scale, height: rect.height * scale))
            guard let mask = image.cgImage(forProposedRect: &size, context: nil, hints: nil) else { return }
            context.saveGState()
            context.translateBy(x: rect.minX, y: rect.maxY)
            context.scaleBy(x: 1, y: -1)
            let target = CGRect(origin: .zero, size: rect.size)
            context.clip(to: target, mask: mask)
            context.setFillColor(color.cgColor)
            context.fill(target)
            context.restoreGState()
        }
        (root ? ink : ink.withAlphaComponent(0.075)).setFill()
        let square = NSBezierPath(roundedRect: CGRect(x: 15, y: 16, width: 34, height: 34), xRadius: 9, yRadius: 9)
        square.fill()
        line.setStroke()
        square.stroke()
        glyph(icon, CGRect(x: 22, y: 23, width: 20, height: 20), root ? base : ink)
        label(title, CGRect(x: 59, y: 13, width: width - 72, height: 19), size: 14.5, bold: true)
        label(subtitle, CGRect(x: 59, y: 35, width: width - 72, height: 17))
        line.setFill()
        CGRect(x: 15, y: 63, width: width - 30, height: 1).fill()
        glyph(statusIcon, CGRect(x: 15, y: 77, width: 13, height: 13), muted)
        label(status, CGRect(x: 34, y: 76, width: width - 128, height: 17))
        label(detail, CGRect(x: width - 92, y: 76, width: 77, height: 17), trailing: true)
    }
}

extension GraphNode {
    var graphIcon: String {
        if isRoot { return "network" }
        if native != nil { return "workflow" }
        return switch role {
        case "Coordinator": "git-branch"
        case "Reviewer": "list-checks"
        case "Researcher": "search"
        case "Tester": "circle-check"
        default: "square-terminal"
        }
    }
    var graphStatusIcon: String {
        switch status {
        case .active: isRoot ? "circle-dot" : "circle-dashed"
        case .unavailable: "circle-alert"
        case .attention: "circle-question-mark"
        case .complete: "circle-check"
        case .waiting: "clock-3"
        }
    }
}
