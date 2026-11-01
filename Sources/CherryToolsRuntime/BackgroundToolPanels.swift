import SwiftUI
import AppKit
import MiniCareUI

@MainActor public enum BackgroundToolPanels {
    private static var panels:[String:NSPanel]=[:]
    private static let lifecycle = PanelLifecycle()
    private final class PanelLifecycle: NSObject, NSWindowDelegate {
        func windowWillClose(_ notification: Notification) {
            guard let panel = notification.object as? NSPanel else { return }
            panel.contentView = nil
            panels = panels.filter { $0.value !== panel }
        }
    }
    public static func show(_ route:String) {
        if route != "archives" {
            let app=URL(fileURLWithPath:route == "displays" ? "/Applications/BetterDisplay.app" : "/Applications/Tinycast.app")
            NSWorkspace.shared.openApplication(at:app,configuration:NSWorkspace.OpenConfiguration());return
        }
        let key="archives"
        if panels[key] == nil {
            let panel=NSPanel(contentRect:NSRect(x:0,y:0,width:860,height:700),styleMask:[.titled,.closable,.resizable,.miniaturizable],backing:.buffered,defer:false)
            panel.title="归档任务";panel.isReleasedWhenClosed=false;panel.delegate=lifecycle
            panel.contentView=NSHostingView(rootView:ScrollView{VStack(alignment:.leading,spacing:20){ArchiveToolsPage()}.padding(24)}.background(CareTheme.canvas).tint(CareTheme.accent))
            panel.minSize=NSSize(width:720,height:540);panels[key]=panel;panel.center()
        }
        panels[key]?.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true)
    }
}
@MainActor public enum BackgroundToolRuntime {
    public static var working:Bool { ArchiveJobs.shared.working }
    public static func open(_ urls:[URL]) {
        var files:[URL]=[]
        for url in urls {
            if url.isFileURL { files.append(url) }
            else if url.host == "tool", ["archives","productivity","displays"].contains(url.lastPathComponent) { BackgroundToolPanels.show(url.lastPathComponent) }
            else { FinderToolActions.handle(url) }
        }
        ArchiveCommands.openMany(files)
    }
    public static func shutdown() async {
        await ArchiveJobs.shared.cancelAll()
    }
}
