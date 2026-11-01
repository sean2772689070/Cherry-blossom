import AppKit
import SwiftUI
import MiniCareCore
import MiniCareUI

@MainActor final class QuickWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func cancelOperation(_ sender: Any?) { NSApp.terminate(nil) }
}

@MainActor final class PanelDelegate: NSObject, NSApplicationDelegate {
    private var window: QuickWindow?
    func applicationDidFinishLaunching(_ notification: Notification) {
        CareBrandAsset.installApplicationIcon()
        if CommandLine.arguments.contains("--appearance-dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if CommandLine.arguments.contains("--appearance-light") { NSApp.appearance = NSAppearance(named: .aqua) }
        let window = QuickWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 650), styleMask: [.borderless], backing: .buffered, defer: false)
        window.title = "Cherry blossom · 快速面板"
        window.level = .popUpMenu; window.hasShadow = true; window.isOpaque = false; window.backgroundColor = .clear
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let root = QuickPanelView(open: { [weak self] in self?.openMain($0) }, quit: {
            DistributedNotificationCenter.default().postNotificationName(MonitorSettings.quitNotification, object: nil, userInfo: nil, deliverImmediately: true)
            NSApp.terminate(nil)
        }, pause: {
            DistributedNotificationCenter.default().postNotificationName(Notification.Name("local.sean.MiniCare.togglePause"), object: nil, userInfo: nil, deliverImmediately: true)
        })
        let view = NSHostingView(rootView: root.clipShape(RoundedRectangle(cornerRadius: 16)))
        window.contentView = view
        func argument(_ flag: String) -> Double? {
            guard let index = CommandLine.arguments.firstIndex(of: flag), CommandLine.arguments.indices.contains(index + 1) else { return nil }
            return Double(CommandLine.arguments[index + 1])
        }
        let x = argument("--anchor-x") ?? NSScreen.main?.frame.midX ?? 500
        let y = argument("--anchor-y") ?? NSScreen.main?.visibleFrame.maxY ?? 800
        let screen = NSScreen.screens.first { $0.frame.contains(NSPoint(x: x, y: y)) } ?? NSScreen.main
        let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1400, height: 900)
        window.setFrameOrigin(NSPoint(x: min(max(area.minX + 8, x - 180), area.maxX - 368), y: max(area.minY + 8, min(y - 658, area.maxY - 658))))
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationDidResignActive(_ notification: Notification) {
        if !CommandLine.arguments.contains("--keep-open") { NSApp.terminate(nil) }
    }
    private func openMain(_ page: String) {
        let mainApp = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        DistributedNotificationCenter.default().postNotificationName(Notification.Name("local.sean.MiniCare.showPage"), object: page, userInfo: nil, deliverImmediately: true)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = ["--page", page]
        NSWorkspace.shared.openApplication(at: mainApp, configuration: configuration) { _, _ in
            Task { @MainActor in NSApp.terminate(nil) }
        }
    }
}

let application = NSApplication.shared
let delegate = PanelDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
