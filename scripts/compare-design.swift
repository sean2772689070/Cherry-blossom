import AppKit
// Compose evidence only; this never modifies either source image.
let paths = Array(CommandLine.arguments.dropFirst())
guard paths.count == 3, let source = NSImage(contentsOfFile: paths[0]), let implementation = NSImage(contentsOfFile: paths[1]) else { fatalError("source, implementation, output required") }
let width = 760, height = 1280
let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width * 2 + 40, pixelsHigh: height + 60, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
NSColor(srgbRed: 0.85, green: 0.85, blue: 0.85, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: width * 2 + 40, height: height + 60).fill()
let labels = ["参考图（品牌与内容按需求调整）", "本机管家 · 实际原生界面"]
for (index, image) in [source, implementation].enumerated() {
    let x = CGFloat(index * (width + 20) + 10)
    let ratio = min(CGFloat(width) / image.size.width, CGFloat(height) / image.size.height)
    let frame = NSRect(x: x, y: CGFloat(height) - image.size.height * ratio + 10, width: image.size.width * ratio, height: image.size.height * ratio)
    image.draw(in: frame)
    (labels[index] as NSString).draw(at: NSPoint(x: x + 8, y: CGFloat(height + 28)), withAttributes: [.font: NSFont.systemFont(ofSize: 21, weight: .semibold), .foregroundColor: NSColor.black])
}
NSGraphicsContext.restoreGraphicsState()
try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: paths[2]))
