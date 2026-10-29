import AppKit

// A 2x TIFF keeps the installer background sharp on Retina displays.
let size = NSSize(width: 660, height: 420)
let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1320, pixelsHigh: 840,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
bitmap.size = size
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
NSGradient(starting: NSColor(srgbRed: 0.98, green: 0.97, blue: 1, alpha: 1),
           ending: NSColor(srgbRed: 0.93, green: 0.91, blue: 0.98, alpha: 1))!
    .draw(in: NSRect(origin: .zero, size: size), angle: -90)

func centered(_ text: String, top: CGFloat, fontSize: CGFloat, weight: NSFont.Weight, color: NSColor) {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    (text as NSString).draw(in: NSRect(x: 28, y: size.height - top - fontSize * 1.5,
                                     width: size.width - 56, height: fontSize * 1.5),
        withAttributes: [.font: NSFont.systemFont(ofSize: fontSize, weight: weight),
                         .foregroundColor: color, .paragraphStyle: paragraph])
}
centered("SimpleRec", top: 38, fontSize: 36, weight: .semibold,
         color: NSColor(srgbRed: 0.17, green: 0.13, blue: 0.27, alpha: 1))
centered("Перетащите в «Программы»", top: 91, fontSize: 18, weight: .regular,
         color: NSColor(srgbRed: 0.39, green: 0.34, blue: 0.49, alpha: 1))

// Finder places the two real, draggable icons on either side of this arrow.
let arrow = NSBezierPath()
arrow.move(to: NSPoint(x: 299, y: 200))
arrow.line(to: NSPoint(x: 357, y: 200))
arrow.move(to: NSPoint(x: 343, y: 214))
arrow.line(to: NSPoint(x: 357, y: 200))
arrow.line(to: NSPoint(x: 343, y: 186))
arrow.lineWidth = 3
arrow.lineCapStyle = .round
arrow.lineJoinStyle = .round
NSColor(srgbRed: 0.55, green: 0.43, blue: 0.78, alpha: 1).setStroke()
arrow.stroke()
centered("Затем откройте SimpleRec из папки «Программы».", top: 350, fontSize: 14,
         weight: .regular, color: NSColor(srgbRed: 0.43, green: 0.38, blue: 0.53, alpha: 1))
NSGraphicsContext.restoreGraphicsState()
try bitmap.representation(using: .tiff, properties: [:])!
    .write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
