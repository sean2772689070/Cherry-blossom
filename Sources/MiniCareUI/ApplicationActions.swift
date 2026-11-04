import AppKit
import Foundation
import MiniCareCore

@MainActor public enum ApplicationActions {
    private static func mayQuit(_ application: NSRunningApplication) -> Bool {
        application.processIdentifier != ProcessInfo.processInfo.processIdentifier
            && application.bundleIdentifier?.hasPrefix("local.sean.MiniCare") != true
            && application.bundleIdentifier != "com.apple.finder"
            && application.bundleURL?.path.hasPrefix("/System/Library/") != true
            && application.activationPolicy != .prohibited
    }
    public static var quittableProcessIDs: Set<Int32> {
        // The sampled groups already contain their PIDs. Avoid filesystem path
        // resolution in every SwiftUI render; the action revalidates paths below.
        Set(NSWorkspace.shared.runningApplications.filter(mayQuit).map(\.processIdentifier))
    }
    public static func applications(for group: ProcessGroup) -> [NSRunningApplication] {
        guard group.path.hasSuffix(".app") else { return [] }
        let resolvedPath = URL(fileURLWithPath: group.path).resolvingSymlinksInPath().path
        return NSWorkspace.shared.runningApplications.filter {
            $0.bundleURL?.resolvingSymlinksInPath().path == resolvedPath
                && mayQuit($0)
        }
    }
    public static func canQuit(_ group: ProcessGroup) -> Bool { !applications(for: group).isEmpty }
    public static func quit(_ group: ProcessGroup, force: Bool = false) -> String {
        let apps = applications(for: group)
        guard !apps.isEmpty else { return "该软件已经退出，或属于不能从这里结束的系统/后台组件。" }
        let accepted = apps.filter { force ? $0.forceTerminate() : $0.terminate() }.count
        if accepted == 0 { return "软件拒绝退出，请先处理其保存对话框；必要时可从退出菜单选择强制退出。" }
        return force ? "已请求强制退出 \(group.name)，占用将在下一次采样刷新。" : "已请求 \(group.name) 正常退出；如果有未保存工作，请在原软件中处理保存提示。"
    }
}
