import AppKit

// Draw the branching mark at every native scale.
let directory = URL(fileURLWithPath: CommandLine.arguments[1])
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let ctx = NSGraphicsContext.current!.cgContext
        ctx.scaleBy(x: CGFloat(pixels)/100, y: CGFloat(pixels)/100)
        let tile = NSBezierPath(roundedRect: NSRect(x: 9, y: 9, width: 82, height: 82), xRadius: 19, yRadius: 19)
        NSGradient(starting: NSColor(white: 0.24, alpha: 1), ending: .black)!.draw(in: tile, angle: -90)
        NSColor.white.set()
        let mark = NSBezierPath()
        mark.move(to: CGPoint(x: 27, y: 32))
        mark.line(to: CGPoint(x: 27, y: 56))
        mark.line(to: CGPoint(x: 50, y: 69))
        mark.line(to: CGPoint(x: 73, y: 56))
        mark.line(to: CGPoint(x: 73, y: 32))
        mark.move(to: CGPoint(x: 50, y: 69))
        mark.line(to: CGPoint(x: 50, y: 32))
        mark.lineWidth = 5
        mark.lineJoinStyle = .round
        mark.stroke()
        for (x,y) in [(27,32),(50,32),(73,32),(50,69)] {
            NSBezierPath(ovalIn: NSRect(x: x-6, y: y-6, width: 12, height: 12)).fill()
        }
        NSGraphicsContext.current = nil
        let suffix = scale == 2 ? "@2x" : ""
        let file = directory.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        try bitmap.representation(using: .png, properties: [:])!.write(to: file)
    }
}
