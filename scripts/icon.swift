import AppKit

// Draw at each native resolution to preserve the small-size silhouette.
let directory = URL(filePath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
let ink = NSColor(srgbRed: 0.024, green: 0.15, blue: 0.28, alpha: 1)
let ocean = NSColor(srgbRed: 0.01, green: 0.55, blue: 0.74, alpha: 1)
let ice = NSColor(srgbRed: 0.60, green: 0.96, blue: 0.95, alpha: 1)
for size in [16, 32, 128, 256, 512] {
  for scale in [1, 2] {
    let n = size * scale
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8, samplesPerPixel: 4,
      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: CGFloat(n) / 1024, y: CGFloat(n) / 1024)
    let bg = NSBezierPath(
      roundedRect: NSRect(x: 102, y: 102, width: 820, height: 820), xRadius: 190, yRadius: 190)
    NSGradient(colors: [ink, ocean])!.draw(in: bg, angle: 70)
    func path(_ points: [CGPoint], _ color: NSColor) {
      let p = NSBezierPath()
      p.move(to: points[0])
      for point in points.dropFirst() { p.line(to: point) }
      p.close()
      color.setFill()
      p.fill()
    }
    path([.init(x: 349, y: 421), .init(x: 647, y: 701), .init(x: 815, y: 421)], ice)
    path([.init(x: 209, y: 421), .init(x: 431, y: 756), .init(x: 683, y: 421)], .white)
    NSColor.white.setFill()
    NSBezierPath(
      roundedRect: NSRect(x: 208, y: 268, width: 608, height: 114), xRadius: 48, yRadius: 48
    ).fill()
    ink.setFill()
    NSBezierPath(ovalIn: NSRect(x: 700, y: 301, width: 48, height: 48)).fill()
    NSGraphicsContext.restoreGraphicsState()
    let file = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
    try rep.representation(using: .png, properties: [:])!.write(
      to: directory.appendingPathComponent(file))
  }
}
