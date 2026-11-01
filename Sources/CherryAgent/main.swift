import AppKit
import Darwin
import CherryToolsCore
import CherryToolsRuntime

@MainActor final class ToolsAgent: NSObject, NSApplicationDelegate {
    private let mouse = MouseTools()
    private var settings = CompanionSettings.load()
    private var lockFD: Int32 = -1
    private var settingsTimer: DispatchSourceTimer?
    func application(_ application:NSApplication,open urls:[URL]) { BackgroundToolRuntime.open(urls) }
    func application(_ application:NSApplication,openFiles filenames:[String]) { BackgroundToolRuntime.open(filenames.map { URL(fileURLWithPath:$0) }); application.reply(toOpenOrPrint:.success) }
    @objc private func receiveURL(_ event:NSAppleEventDescriptor,reply:NSAppleEventDescriptor) {
        if let text=event.paramDescriptor(forKeyword:keyDirectObject)?.stringValue,let url=URL(string:text) { BackgroundToolRuntime.open([url]) }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self,andSelector:#selector(receiveURL(_:reply:)),forEventClass:AEEventClass(kInternetEventClass),andEventID:AEEventID(kAEGetURL))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cherry-tools-\(getuid())")
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        catch { NSApp.terminate(nil); return }
        lockFD = open(folder.appendingPathComponent("instance.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { NSApp.terminate(nil); return }

        DistributedNotificationCenter.default().addObserver(self, selector: #selector(reload), name: Notification.Name("local.sean.MiniCare.toolsChanged"), object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(readiness(_:)), name: Notification.Name("local.sean.MiniCare.agentReadiness"), object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(quit), name: Notification.Name("local.sean.MiniCare.quitAll"), object: nil)
        reload()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 30, repeating: 30, leeway: .seconds(2))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, CompanionSettings.load() != self.settings else { return }
                self.reload()
            }
        }
        timer.resume(); settingsTimer = timer
    }
    @objc private func reload() {
        mouse.stop(); settings = CompanionSettings.load()
        writeStatus(AXIsProcessTrusted() ? "鼠标工具权限已生效。" : "鼠标工具需要辅助功能权限。")
        do { try mouse.start(settings.mouse) }
        catch { writeStatus(error.localizedDescription) }
        // Finder and file-open requests remain available even with input tools off.
    }
    @objc private func readiness(_ note: Notification) {
        guard let nonce = note.object as? String, nonce.count <= 64 else { return }
        DistributedNotificationCenter.default().postNotificationName(Notification.Name("local.sean.MiniCare.agentReadinessReply"), object: nonce, userInfo: ["pid": Int(getpid()), "trusted": AXIsProcessTrusted(), "active": mouse.active, "dedicatedEventLoop": mouse.hasDedicatedEventLoop], deliverImmediately: true)
    }
    private func writeStatus(_ text: String) {
        let url = CompanionSettings.fileURL.deletingLastPathComponent().appendingPathComponent("agent-status.txt")
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }
    @objc private func quit() { mouse.stop(); Task { await BackgroundToolRuntime.shutdown(); NSApp.terminate(nil) } }
}
let application = NSApplication.shared
let delegate = ToolsAgent()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
