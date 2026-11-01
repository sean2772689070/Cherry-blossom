import SwiftUI
import AppKit
import MiniCareUI
import UniformTypeIdentifiers

struct IntegrationsPage: View {
    var body: some View {
        PageHeading(title: "工具集成", subtitle: "让专业工具各司其职，避免重复后台与快捷键冲突。")
        IntegrationCard(title: "Tinycast", identifier: "com.tinycast.app", symbol: "command", detail: "启动器、剪贴板、窗口管理、AI、翻译与扩展沿用 Tinycast。历史和原有快捷键保留。")
        IntegrationCard(title: "BetterDisplay", identifier: "pro.betterdisplay.BetterDisplay", symbol: "display", detail: "显示器亮度、HiDPI 与显示模式由 BetterDisplay 管理。")
    }
}
private struct IntegrationCard: View {
    let title: String
    let identifier: String
    let symbol: String
    let detail: String
    @State private var url: URL?
    @State private var status = "正在定位…"
    @State private var message: String?
    var body: some View {
        Card {
            HStack(alignment: .top, spacing: 14) {
                CareSymbol(symbol, size: 23)
                VStack(alignment: .leading, spacing: 8) {
                    Text(title).font(.headline)
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                    Text(status).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                Button("选择位置…") { choose() }
                Button("打开") {
                    guard let url else { return }
                    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                        if let error { Task { @MainActor in message = error.localizedDescription } }
                    }
                }.disabled(url == nil)
            }
        }
        .task { resolve() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in resolve() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in resolve() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in resolve() }
        .alert(title, isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) { Button("知道了") { message = nil } } message: { Text(message ?? "") }
    }
    private var key: String { "integration.path." + identifier }
    private func resolve() {
        let saved = UserDefaults.standard.string(forKey: key).map { URL(fileURLWithPath: $0) }
        let candidates = [NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == identifier }?.bundleURL, saved, NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier)]
        url = candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) && Bundle(url: $0)?.bundleIdentifier == identifier }
        if let url { status = "已定位 · " + url.path }
        else if let saved { status = (saved.path.hasPrefix("/Volumes/") ? "保存位置离线或已移动 · " : "原位置不可用 · ") + saved.path }
        else { status = "未找到已安装应用，可选择应用位置" }
    }
    private func choose() {
        let picker = NSOpenPanel(); picker.allowedContentTypes = [.application]; picker.canChooseDirectories = false
        guard picker.runModal() == .OK, let selected = picker.url else { return }
        guard Bundle(url: selected)?.bundleIdentifier == identifier else { message = "请选择正确的 \(title) 应用。"; return }
        UserDefaults.standard.set(selected.path, forKey: key); resolve()
    }
}
