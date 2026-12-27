import AppKit
// Draws the sample app's icon: a sun coming up over a hill. Original artwork, no system symbols.
let folder = CommandLine.arguments[1]
func draw(_ px: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let u = CGFloat(px) / 1024
    let tile = NSRect(x: 100 * u, y: 100 * u, width: 824 * u, height: 824 * u)
    let shape = NSBezierPath(roundedRect: tile, xRadius: 186 * u, yRadius: 186 * u)
    shape.addClip()
    NSGradient(colors: [NSColor(srgbRed: 0.36, green: 0.66, blue: 0.93, alpha: 1), NSColor(srgbRed: 0.72, green: 0.88, blue: 0.98, alpha: 1)])!.draw(in: tile, angle: -90)
    NSColor(srgbRed: 1, green: 0.82, blue: 0.30, alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: 352 * u, y: 380 * u, width: 320 * u, height: 320 * u)).fill()
    let back = NSBezierPath(); back.move(to: NSPoint(x: 100 * u, y: 420 * u))
    back.curve(to: NSPoint(x: 924 * u, y: 500 * u), controlPoint1: NSPoint(x: 380 * u, y: 640 * u), controlPoint2: NSPoint(x: 620 * u, y: 330 * u))
    back.line(to: NSPoint(x: 924 * u, y: 100 * u)); back.line(to: NSPoint(x: 100 * u, y: 100 * u)); back.close()
    NSColor(srgbRed: 0.35, green: 0.72, blue: 0.52, alpha: 1).setFill(); back.fill()
    let front = NSBezierPath(); front.move(to: NSPoint(x: 100 * u, y: 270 * u))
    front.curve(to: NSPoint(x: 924 * u, y: 330 * u), controlPoint1: NSPoint(x: 420 * u, y: 250 * u), controlPoint2: NSPoint(x: 600 * u, y: 520 * u))
    front.line(to: NSPoint(x: 924 * u, y: 100 * u)); front.line(to: NSPoint(x: 100 * u, y: 100 * u)); front.close()
    NSColor(srgbRed: 0.20, green: 0.57, blue: 0.42, alpha: 1).setFill(); front.fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}
for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try! draw(px).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(folder)/icon_\(name).png"))
}
