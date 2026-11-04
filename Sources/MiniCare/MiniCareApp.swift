import MiniCareDevelopment
import MiniCareCore
import SwiftUI
import AppKit
import ServiceManagement
import MiniCareUI
import CherryToolsCore
import CherryToolsRuntime

@MainActor
enum MonitorLifecycle {
    static var monitorURL: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LoginItems/MiniCareMonitor.app") }
    static var monitorIdentifier: String { Bundle(url: monitorURL)?.bundleIdentifier ?? "local.sean.MiniCare.monitor" }
    static func startMonitor() async {
        guard !NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == monitorIdentifier }) else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        _ = try? await NSWorkspace.shared.openApplication(at: monitorURL, configuration: configuration)
    }
    static var loginService: SMAppService { SMAppService.loginItem(identifier: monitorIdentifier) }
    static func registerLoginItem(refresh: Bool = false) async throws {
        // Local certificates have no Apple Team ID. Give each helper build a distinct
        // identity so Background Task Management cannot reuse a previous CDHash pin.
        let previous = UserDefaults.standard.string(forKey: "registeredMonitorIdentifier") ?? "local.sean.MiniCare.monitor"
        if previous != monitorIdentifier {
            let oldService = SMAppService.loginItem(identifier: previous)
            if oldService.status == .enabled || oldService.status == .requiresApproval { try await oldService.unregister() }
        }
        if refresh && loginService.status == .enabled { try await loginService.unregister() }
        if loginService.status != .enabled { try loginService.register() }
        UserDefaults.standard.set(monitorIdentifier, forKey: "registeredMonitorIdentifier")
    }
    static var loginStatus: String {
        switch loginService.status {
        case .enabled: "已启用登录自启动"
        case .requiresApproval: "等待在系统设置中允许"
        case .notRegistered: "未启用登录自启动"
        case .notFound: "系统找不到登录组件"
        @unknown default: "系统返回未知状态"
        }
    }
}

@MainActor final class FrontendDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(receiveURL(_:reply:)), forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }
    @objc private func receiveURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let value = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue, let url = URL(string: value) else { return }
        ToolsBackgroundClient.open(url)
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { ToolsBackgroundClient.open(url) }
    }
    func application(_ application: NSApplication, openFiles filenames: [String]) {
        ToolsBackgroundClient.openFiles(filenames.prefix(200).map { URL(fileURLWithPath:$0) })
        application.reply(toOpenOrPrint: .success)
    }
    func applicationWillFinishLaunching(_ notification: Notification) {
        CareBrandAsset.installApplicationIcon()
        if CommandLine.arguments.contains("--appearance-dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if CommandLine.arguments.contains("--appearance-light") { NSApp.appearance = NSAppearance(named: .aqua) }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        return .terminateNow
    }
}

@main
struct MiniCareApp: App {
    @NSApplicationDelegateAdaptor(FrontendDelegate.self) private var delegate
    @StateObject private var model = AppModel(startMonitoring: !CommandLine.arguments.contains(where: { ["--diagnose-development", "--diagnose-junk", "--diagnose-comprehensive", "--diagnose-helper-transport", "--diagnose", "--diagnose-maintenance", "--diagnose-tools", "--migrate-archives", "--benchmark-scans", "--register-login", "--unregister-login", "--login-status", "--quit-all", "--close-frontend", "--install-helper", "--privileged"].contains($0) }))
    var body: some Scene {
        WindowGroup("Cherry blossom", id: "dashboard") {
            DashboardView().environmentObject(model).frame(minWidth: 980, minHeight: 680)
                .task {
                    if CommandLine.arguments.contains("--diagnose-development") {
                        do {
                            let snapshot = try await DevelopmentEnvironmentService.shared.scan()
                            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                            print(String(decoding: try encoder.encode(snapshot), as: UTF8.self))
                        } catch { print("DEVELOPMENT_ERROR=\(error.localizedDescription)"); exit(EXIT_FAILURE) }
                        NSApplication.shared.terminate(nil)
                    } else if CommandLine.arguments.contains("--diagnose-junk") {
                        await JunkCleanupDiagnostics.run(); NSApplication.shared.terminate(nil)
                    } else if CommandLine.arguments.contains("--diagnose-comprehensive") {
                        await ComprehensiveDiagnostics.run(); NSApplication.shared.terminate(nil)
                    } else if CommandLine.arguments.contains("--diagnose-helper-transport") {
                        let result = await Task.detached { PrivilegedOperations.transportDiagnostics() }.value
                        if let data = try? JSONSerialization.data(withJSONObject: result, options: .sortedKeys) { print(String(decoding: data, as: UTF8.self)) }
                        NSApplication.shared.terminate(nil)
                    } else if CommandLine.arguments.contains("--diagnose") {
                        await Diagnostics.run(); NSApplication.shared.terminate(nil)
                    } else if CommandLine.arguments.contains("--diagnose-tools") {
                        await ToolsDiagnostics.run(); NSApplication.shared.terminate(nil)
                    } else if CommandLine.arguments.contains("--migrate-archives") {
                        do { let types=try await ArchiveAssociations.migrate(); print("ARCHIVE_ASSOCIATIONS="+types.joined(separator:",")) }
                        catch { print("ARCHIVE_ASSOCIATIONS_ERROR="+error.localizedDescription) }
                        NSApplication.shared.terminate(nil)
                    } else if CommandLine.arguments.contains("--diagnose-maintenance") {
                        await MaintenanceDiagnostics.run(); NSApplication.shared.terminate(nil)
                    } else if CommandLine.arguments.contains("--benchmark-scans") {
                        await Diagnostics.benchmarkScans(); NSApplication.shared.terminate(nil)
                    } else if CommandLine.arguments.contains("--install-helper") {
                        do { try HelperInstaller.install(); print("HELPER_STATUS=\(HelperInstaller.status)") }
                        catch { print("HELPER_ERROR=\(error.localizedDescription)"); exit(EXIT_FAILURE) }
                        NSApplication.shared.terminate(nil)
                    } else if let index = CommandLine.arguments.firstIndex(of: "--privileged"), CommandLine.arguments.indices.contains(index + 1) {
                        let command = CommandLine.arguments[index + 1]
                        let result = await Task.detached { PrivilegedOperations.request(command, timeout: 8) }.value
                        print(result.raw.isEmpty ? result.message : result.raw)
                        NSApplication.shared.terminate(nil)
                    } else if CommandLine.arguments.contains("--register-login") {
                        do {
                            try await MonitorLifecycle.registerLoginItem(refresh: CommandLine.arguments.contains("--refresh-login"))
                            print("LOGIN_STATUS=\(MonitorLifecycle.loginStatus)")
                            print("LOGIN_IDENTIFIER=\(MonitorLifecycle.monitorIdentifier)")
                        }
                        catch { print("LOGIN_ERROR=\(error.localizedDescription)"); exit(EXIT_FAILURE) }
                        NSApplication.shared.terminate(nil)
                    } else if CommandLine.arguments.contains("--unregister-login") {
                        do {
                            if MonitorLifecycle.loginService.status == .enabled || MonitorLifecycle.loginService.status == .requiresApproval {
                                try await MonitorLifecycle.loginService.unregister()
                            }
                            print("LOGIN_STATUS=\(MonitorLifecycle.loginStatus)")
                        }
                        catch { print("LOGIN_ERROR=\(error.localizedDescription)"); exit(EXIT_FAILURE) }
                        NSApplication.shared.terminate(nil)
                    } else if CommandLine.arguments.contains("--login-status") {
                        print("LOGIN_STATUS=\(MonitorLifecycle.loginStatus)")
                        NSApplication.shared.terminate(nil)
                    } else if CommandLine.arguments.contains("--quit-all") {
                        DistributedNotificationCenter.default().postNotificationName(MonitorSettings.quitNotification, object: nil, userInfo: nil, deliverImmediately: true)
                        for application in NSWorkspace.shared.runningApplications where ["local.sean.MiniCare", "local.sean.MiniCare.panel"].contains(application.bundleIdentifier ?? "") && application.processIdentifier != ProcessInfo.processInfo.processIdentifier { application.terminate() }
                        NSApplication.shared.terminate(nil)
                    } else if CommandLine.arguments.contains("--close-frontend") {
                        for application in NSWorkspace.shared.runningApplications where application.bundleIdentifier == "local.sean.MiniCare" && application.processIdentifier != ProcessInfo.processInfo.processIdentifier { application.terminate() }
                        NSApplication.shared.terminate(nil)
                    }
                }
        }
        .defaultSize(width: 1120, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appTermination) {
                Button("关闭主界面，保留菜单栏") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
                Button("彻底退出（停止工具与归档任务）") {
                    DistributedNotificationCenter.default().postNotificationName(MonitorSettings.quitNotification, object: nil, userInfo: nil, deliverImmediately: true)
                    NSApplication.shared.terminate(nil)
                }.keyboardShortcut("q", modifiers: [.command, .option])
            }
        }
    }
}
