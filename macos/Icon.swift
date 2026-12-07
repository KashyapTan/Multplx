import AppKit

let source = URL(fileURLWithPath: CommandLine.arguments[1])
let directory = URL(fileURLWithPath: CommandLine.arguments[2])
let statusLogo = URL(fileURLWithPath: CommandLine.arguments[3])
guard let mark = NSImage(contentsOf: source), mark.isValid else {
    fatalError("Cannot render the Xpdite logo at \(source.path)")
}

func png(width: Int, height: Int, render: (CGContext) -> Void) -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    render(NSGraphicsContext.current!.cgContext)
    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])!
}

// Ship a transparent image that AppKit can load as a status template on every supported macOS version.
try png(width: Int(mark.size.width), height: Int(mark.size.height)) { _ in
    mark.draw(in: NSRect(origin: .zero, size: mark.size))
}.write(to: statusLogo)

for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let suffix = scale == 2 ? "@2x" : ""
        let file = directory.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        try png(width: pixels, height: pixels) { context in
            context.scaleBy(x: CGFloat(pixels) / 100, y: CGFloat(pixels) / 100)
            let tile = NSBezierPath(roundedRect: NSRect(x: 9, y: 9, width: 82, height: 82), xRadius: 19, yRadius: 19)
            NSGradient(starting: NSColor(white: 0.20, alpha: 1), ending: NSColor(white: 0.06, alpha: 1))!
                .draw(in: tile, angle: -90)
            let width: CGFloat = 64
            let height = width * mark.size.height / mark.size.width
            mark.draw(in: NSRect(x: (100 - width) / 2, y: (100 - height) / 2, width: width, height: height))
        }.write(to: file)
    }
}
