import AppKit
import Foundation

let output = URL(fileURLWithPath: CommandLine.arguments[1])
for (name, symbol, color) in [
    ("tinycast-dual-translate", "translate", NSColor.systemIndigo),
    ("tinycast-local-toolkit", "text.viewfinder", NSColor.systemTeal)
] {
    let image = NSImage(size: NSSize(width: 128, height: 128))
    image.lockFocus()
    color.setFill()
    NSBezierPath(roundedRect: NSRect(x: 4, y: 4, width: 120, height: 120), xRadius: 28, yRadius: 28).fill()
    let configuration = NSImage.SymbolConfiguration(pointSize: 65, weight: .medium)
        .applying(.init(paletteColors: [.white]))
    if let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(configuration) {
        let ratio = min(78 / icon.size.width, 78 / icon.size.height)
        let size = NSSize(width: icon.size.width * ratio, height: icon.size.height * ratio)
        icon.draw(in: NSRect(x: (128 - size.width) / 2, y: (128 - size.height) / 2, width: size.width, height: size.height))
    }
    image.unlockFocus()
    if let tiff = image.tiffRepresentation,
        let bitmap = NSBitmapImageRep(data: tiff), let data = bitmap.representation(using: .png, properties: [:]) {
        try data.write(to: output.appendingPathComponent("\(name)/assets/icon.png"))
    }
}
