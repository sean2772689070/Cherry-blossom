import SwiftUI
import AppKit
import Darwin
import ServiceManagement
import MiniCareCore
import MiniCareUI
import CherryToolsCore

struct FeatureReadinessView: View {
    @State private var helper = "检查中"
    @State private var monitor = "检查中"
    @State private var mouse = "尚未收到工具组件回应"
    @State private var files = "检查中"
    @State private var nonce = UUID().uuidString
    var body: some View {
        Card(title: "功能就绪检查") {
            readiness("登录后恢复", value: MonitorLifecycle.loginStatus) { SMAppService.openSystemSettingsLoginItems() }
            readiness("菜单栏监控", value: monitor) { Task { await MonitorLifecycle.startMonitor(); await refresh() } }
            readiness("风扇权限助手", value: helper) {
                do { try HelperInstaller.install() } catch { helper = error.localizedDescription }
                Task { await refresh() }
            }
            readiness("鼠标辅助功能", value: mouse) {
                ToolsAgentLifecycle.apply()
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            }
            readiness("受保护文件访问", value: files) {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
            }
            if let issue = ToolConfigurationFile.load(FinderToolsConfiguration.self, at: FinderToolsConfiguration.fileURL).issue { Text(issue).font(.caption).foregroundStyle(.orange) }
            if let issue = FanPreferences.loadIssue { Text(issue).font(.caption).foregroundStyle(.orange) }
            if let issue = ConfigurationFile.load(MonitorSettings.self, at: MonitorSettings.preferencesURL).issue { Text(issue).font(.caption).foregroundStyle(.orange) }
            if let issue = ToolConfigurationFile.load(CompanionSettings.self, at: CompanionSettings.fileURL).issue { Text(issue).font(.caption).foregroundStyle(.orange) }
            Text("文件访问只检测一个实际存在的受保护文件；结果不代表所有目录均可读取。关闭主界面后，菜单栏、鼠标和归档任务独立运行。")
                .font(.caption).foregroundStyle(.secondary)
            HStack { Spacer(); Button("重新检查") { Task { await refresh() } } }
        }
        .task { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await refresh() } }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("local.sean.MiniCare.agentReadinessReply"))) { note in
            guard note.object as? String == nonce,
                  let pid = note.userInfo?["pid"] as? Int,
                  NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == "local.sean.MiniCare.tools" && $0.processIdentifier == pid }) else { return }
            let trusted = note.userInfo?["trusted"] as? Bool == true
            let active = note.userInfo?["active"] as? Bool == true
            mouse = active ? "已连接 · 独立事件线程处理滚动" : trusted ? "已授权 · 滚动处理未启用" : "组件已回应 · 需要辅助功能权限"
        }
    }
    private func readiness(_ title: String, value: String, action: @escaping () -> Void) -> some View {
        HStack(alignment: .top) {
            Text(title).frame(width: 120, alignment: .leading)
            Text(value).foregroundStyle(.secondary).textSelection(.enabled)
            Spacer(); Button("检查 / 设置", action: action)
        }.font(.callout)
    }
    private func refresh() async {
        nonce = UUID().uuidString; mouse = "等待工具组件回应；未启动时请启用鼠标功能"
        DistributedNotificationCenter.default().postNotificationName(Notification.Name("local.sean.MiniCare.agentReadiness"), object: nonce, userInfo: nil, deliverImmediately: true)
        let result = await Task.detached { (HelperInstaller.installationSupported ? PrivilegedOperations.request("STATUS") : PrivilegedResult(ok: false, message: HelperInstaller.unavailableReason, raw: ""), MonitorIPC.fetch()) }.value
        if let status = FanStatus(result.0.raw) {
            helper = status.version >= 9 ? status.supported ? "已连接 · 新算法可用" : "已连接 · 当前机型只读" : "已连接 · 需要更新助手"
        } else { helper = result.0.message }
        monitor = result.1.map { $0.monitorPaused == true ? "指标采样暂停，风扇心跳继续" : Date().timeIntervalSince($0.updated) < 15 ? "已连接 · 数据正在更新" : "快照已过期，请检查菜单栏组件" } ?? "未连接"
        let probe = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Safari/History.db")
        let fd = Darwin.open(probe.path, O_RDONLY | O_NOFOLLOW)
        if fd >= 0 { close(fd); files = "Safari 历史文件抽样读取成功" }
        else { files = errno == ENOENT ? "抽样文件不存在，尚不能确认权限" : "受保护文件无法读取，可按需授权" }
    }
}
