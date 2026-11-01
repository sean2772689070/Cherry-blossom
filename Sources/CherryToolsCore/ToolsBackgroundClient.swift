import AppKit

public enum ToolsBundle {
    public static var host: URL {
        let bundle=Bundle.main.bundleURL
        if Bundle.main.bundleIdentifier == "local.sean.MiniCare.tools" {
            return bundle.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        }
        return bundle
    }
    public static var agent: URL { host.appendingPathComponent("Contents/Library/CherryAgent.app") }
}
@MainActor public enum ToolsBackgroundClient {
    public static func open(_ url: URL) {
        if url.isFileURL { openFiles([url]);return }
        guard var components=URLComponents(url:url,resolvingAgainstBaseURL:false) else{return}
        components.scheme="cherry-tools"
        if let request=components.url { send([request]) }
    }
    public static func openFiles(_ files:[URL]) { if !files.isEmpty { send(files) } }
    public static func show(_ route:String) { if let url=URL(string:"cherry-tools://tool/"+route) { send([url]) } }
    private static func send(_ urls:[URL]) {
        let configuration=NSWorkspace.OpenConfiguration();configuration.activates=false
        NSWorkspace.shared.open(urls,withApplicationAt:ToolsBundle.agent,configuration:configuration) { _,error in
            if let error { Task { @MainActor in let alert=NSAlert();alert.messageText="后台工具暂不可用";alert.informativeText=error.localizedDescription;alert.runModal() } }
        }
    }
}
