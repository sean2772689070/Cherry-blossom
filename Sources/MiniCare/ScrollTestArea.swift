import SwiftUI
import AppKit
import MiniCareUI

/// Receives the final native scroll events inside this control only; no additional event tap.
struct ScrollTestArea: NSViewRepresentable {
    func makeNSView(context: Context) -> ScrollTestView { ScrollTestView() }
    func updateNSView(_ nsView: ScrollTestView, context: Context) {}
}
final class ScrollTestView: NSView {
    private var x: CGFloat = 0, y: CGFloat = 0
    private var events = 0
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true); setAccessibilityRole(.group)
        setAccessibilityLabel("滚动测试区。鼠标移入后滚动，可用方向键测试原生响应，双击重置。")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func scrollWheel(with event: NSEvent) {
        x = min(10000, max(-10000, x + event.scrollingDeltaX)); y = min(10000, max(-10000, y + event.scrollingDeltaY))
        events += 1; needsDisplay = true
    }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode { case 123: x -= 20; case 124: x += 20; case 125: y -= 20; case 126: y += 20; default: super.keyDown(with: event) }
        needsDisplay = true
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.clickCount == 2 { x = 0; y = 0; events = 0; needsDisplay = true }
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill(); bounds.fill()
        NSColor.separatorColor.setStroke()
        let grid = NSBezierPath()
        for i in -1...12 {
            let offset = CGFloat(i) * 40
            grid.move(to: NSPoint(x: offset + x.truncatingRemainder(dividingBy: 40), y: 0)); grid.line(to: NSPoint(x: offset + x.truncatingRemainder(dividingBy: 40), y: bounds.height))
            grid.move(to: NSPoint(x: 0, y: offset + y.truncatingRemainder(dividingBy: 40))); grid.line(to: NSPoint(x: bounds.width, y: offset + y.truncatingRemainder(dividingBy: 40)))
        }
        grid.lineWidth = 0.5; grid.stroke()
        let text = "水平 \(Int(x)) · 垂直 \(Int(y)) · 收到 \(events) 次滚动\nShift 暂停平滑 · Option 加速 · Command 原生\n双击重置；在本区滚动不会移动设置页"
        (text as NSString).draw(in: bounds.insetBy(dx: 16, dy: 18), withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor])
    }
}
