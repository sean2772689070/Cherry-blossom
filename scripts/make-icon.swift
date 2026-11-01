import AppKit

// Reproducible vector artwork for the Cherry blossom application mark.
// This script only renders build assets; none of this work runs in the monitor.
let output = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "Assets")
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
let size = 1024
let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
let context = NSGraphicsContext(bitmapImageRep: bitmap)!
NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
NSColor.clear.setFill(); NSRect(x: 0, y: 0, width: size, height: size).fill()
// Original five-petal blossom. Drawn once at build time, never by the sampler.
let scale = CGFloat(size) / 100
NSGraphicsContext.current?.cgContext.scaleBy(x: scale, y: scale)
let plate = NSBezierPath(roundedRect: NSRect(x: 7, y: 7, width: 86, height: 86), xRadius: 21, yRadius: 21)
NSGraphicsContext.saveGraphicsState()
let shadow = NSShadow(); shadow.shadowColor = NSColor(calibratedRed: 0.48, green: 0.13, blue: 0.28, alpha: 0.16)
shadow.shadowOffset = NSSize(width: 0, height: -0.7); shadow.shadowBlurRadius = 1.2; shadow.set()
NSColor(calibratedRed: 0.98, green: 0.88, blue: 0.92, alpha: 1).setFill(); plate.fill()
NSGraphicsContext.restoreGraphicsState()
NSGradient(colors: [NSColor(calibratedRed: 0.96, green: 0.79, blue: 0.86, alpha: 1), NSColor(calibratedRed: 1, green: 0.96, blue: 0.98, alpha: 1)])!.draw(in: plate, angle: 70)
NSColor.white.withAlphaComponent(0.8).setStroke(); plate.lineWidth = 0.45; plate.stroke()
for index in 0..<5 {
    NSGraphicsContext.saveGraphicsState()
    let transform = AffineTransform(translationByX: 50, byY: 49)
    (transform as NSAffineTransform).concat()
    let rotation = AffineTransform(rotationByDegrees: CGFloat(index) * 72)
    (rotation as NSAffineTransform).concat()
    let petal = NSBezierPath()
    petal.move(to: NSPoint(x: 0, y: -2))
    petal.curve(to: NSPoint(x: -8, y: 29), controlPoint1: NSPoint(x: -17, y: 7), controlPoint2: NSPoint(x: -18, y: 22))
    petal.line(to: NSPoint(x: -1, y: 24)); petal.line(to: NSPoint(x: 5, y: 30))
    petal.curve(to: NSPoint(x: 0, y: -2), controlPoint1: NSPoint(x: 20, y: 23), controlPoint2: NSPoint(x: 16, y: 8))
    petal.close()
    NSGradient(colors: [NSColor(calibratedRed: 0.69, green: 0.22, blue: 0.40, alpha: 1), NSColor(calibratedRed: 0.91, green: 0.43, blue: 0.61, alpha: 1)])!.draw(in: petal, angle: 90)
    NSColor.white.withAlphaComponent(0.45).setStroke(); petal.lineWidth = 0.4; petal.stroke()
    NSGraphicsContext.restoreGraphicsState()
}
NSColor(calibratedRed: 1, green: 0.91, blue: 0.94, alpha: 1).setStroke()
for index in 0..<5 {
    let angle = Double(index) * 2 * Double.pi / 5 + Double.pi / 2
    let line = NSBezierPath(); line.move(to: NSPoint(x: 50, y: 49))
    let end = NSPoint(x: 50 + cos(angle) * 10, y: 49 + sin(angle) * 10)
    line.line(to: end); line.lineWidth = 1; line.stroke()
    NSColor(calibratedRed: 1, green: 0.91, blue: 0.94, alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: end.x - 1.2, y: end.y - 1.2, width: 2.4, height: 2.4)).fill()
}
NSColor.white.setFill(); NSBezierPath(ovalIn: NSRect(x: 48.4, y: 47.4, width: 3.2, height: 3.2)).fill()
NSGraphicsContext.restoreGraphicsState()
let png = bitmap.representation(using: .png, properties: [:])!
try png.write(to: output.appendingPathComponent("AppIcon-source.png"))
let iconset = output.appendingPathComponent("AppIcon.iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for dimension in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = dimension * scale
        let resized = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: resized)
        NSGraphicsContext.current?.imageInterpolation = .high
        let image = NSImage(size: NSSize(width: size, height: size)); image.addRepresentation(bitmap)
        image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        let data = resized.representation(using: .png, properties: [:])!
        let name = "icon_\(dimension)x\(dimension)\(scale == 2 ? "@2x" : "").png"
        try data.write(to: iconset.appendingPathComponent(name))
        if pixels == 128 { try data.write(to: output.appendingPathComponent("AppIcon-preview.png")) }
    }
}
