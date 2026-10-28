import AppKit

let destination = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let context = NSGraphicsContext.current!.cgContext
        context.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
        let tile = NSBezierPath(roundedRect: NSRect(x: 66, y: 66, width: 892, height: 892), xRadius: 205, yRadius: 205)
        NSGradient(starting: NSColor(srgbRed: 0.38, green: 0.26, blue: 0.91, alpha: 1),
                   ending: NSColor(srgbRed: 0.66, green: 0.35, blue: 0.96, alpha: 1))!.draw(in: tile, angle: 60)
        NSColor.white.setStroke()
        let camera = NSBezierPath(roundedRect: NSRect(x: 247, y: 455, width: 390, height: 268), xRadius: 62, yRadius: 62)
        camera.lineWidth = 35; camera.stroke()
        let lens = NSBezierPath()
        lens.move(to: NSPoint(x: 637, y: 625)); lens.line(to: NSPoint(x: 777, y: 700))
        lens.line(to: NSPoint(x: 777, y: 478)); lens.line(to: NSPoint(x: 637, y: 553))
        lens.lineWidth = 35; lens.lineJoinStyle = .round; lens.stroke()
        NSColor.white.withAlphaComponent(0.95).setFill()
        for (y, width) in [(350.0, 530.0), (263.0, 345.0)] {
            NSBezierPath(roundedRect: NSRect(x: 247, y: y, width: width, height: 30), xRadius: 15, yRadius: 15).fill()
        }
        NSColor(srgbRed: 1, green: 0.34, blue: 0.43, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: 298, y: 603, width: 62, height: 62)).fill()
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: destination.appendingPathComponent(name))
    }
}
