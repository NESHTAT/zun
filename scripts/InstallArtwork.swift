import AppKit

let app = URL(fileURLWithPath: CommandLine.arguments[1])
let output = URL(fileURLWithPath: CommandLine.arguments[2])
let fox = NSImage(contentsOf: app.appendingPathComponent("Contents/Resources/Web/onyx.svg"))!
let size = NSSize(width: 660, height: 410)
let image = NSImage(size: size)
func gray(_ value: CGFloat) -> NSColor { NSColor(white: value, alpha: 1) }
func label(_ value: String, _ points: CGFloat, _ weight: NSFont.Weight, _ shade: CGFloat,
           x: CGFloat = 330, y: CGFloat) {
    let text = NSAttributedString(string: value, attributes: [
        .font: NSFont.systemFont(ofSize: points, weight: weight), .foregroundColor: gray(shade)
    ])
    text.draw(at: NSPoint(x: (x - text.size().width / 2).rounded(), y: size.height - y - text.size().height / 2))
}

for scale in [1, 2] {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 660 * scale, pixelsHigh: 410 * scale,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)!
    bitmap.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    NSGradient(starting: gray(1), ending: gray(0.95))!.draw(in: NSRect(origin: .zero, size: size), angle: -90)
    // Finder may reserve 32 pt for the title and another 28 pt for its path bar.
    // Keep the entire composition in the first 350 pt of the background.
    fox.draw(in: NSRect(x: 264, y: 334, width: 52, height: 52))
    label("ZUN", 34, .bold, 0.1, x: 360, y: 50)
    let path = NSBezierPath()
    path.move(to: NSPoint(x: 300, y: 248))
    path.line(to: NSPoint(x: 360, y: 248))
    path.move(to: NSPoint(x: 348, y: 260))
    path.line(to: NSPoint(x: 360, y: 248))
    path.line(to: NSPoint(x: 348, y: 236))
    path.lineCapStyle = .round
    path.lineJoinStyle = .round
    path.lineWidth = 2.5
    gray(0.35).setStroke()
    path.stroke()
    label("Drag ZUN to Applications", 20, .semibold, 0.1, y: 283)
    label("Перетащите ZUN в папку «Программы»", 16, .regular, 0.32, y: 311)
    NSGraphicsContext.restoreGraphicsState()
    image.addRepresentation(bitmap)
}
try image.tiffRepresentation!.write(to: output.appendingPathComponent("Install.tiff"))
