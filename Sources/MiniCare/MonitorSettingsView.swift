import SwiftUI
import ServiceManagement
import MiniCareCore
import MiniCareUI

struct MonitorSettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var settings = MonitorSettings.load()
    @State private var loginEnabled = MonitorLifecycle.loginService.status == .enabled
    @State private var loginStatus = MonitorLifecycle.loginStatus
    @State private var errorMessage: String?
    var body: some View {
        Card(title: "状态栏自定义") {
            Text("参照双行布局，选择需要显示的指标并调整顺序。数值每 \(Int(settings.interval)) 秒更新；未读取到的指标显示 —。")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(Array(settings.order.enumerated()), id: \.element.id) { index, metric in
                HStack {
                    Toggle(metric.name, isOn: Binding(get: { settings.enabled.contains(metric) }, set: { enabled in
                        if enabled { settings.enabled.insert(metric) }
                        else if settings.enabled.count > 1 { settings.enabled.remove(metric) }
                    }))
                    Spacer()
                    Text(metric.label).font(.caption.monospaced()).foregroundStyle(.secondary)
                    Button { settings.order.swapAt(index, index - 1) } label: { Image(systemName: "arrow.up") }.disabled(index == 0).help("向左移动")
                    Button { settings.order.swapAt(index, index + 1) } label: { Image(systemName: "arrow.down") }.disabled(index == settings.order.count - 1).help("向右移动")
                }
            }
            Divider()
            Picker("刷新间隔", selection: $settings.interval) {
                Text("1 秒").tag(1.0); Text("2 秒 · 默认").tag(2.0); Text("5 秒 · 更低占用").tag(5.0)
            }.pickerStyle(.segmented)
            Picker("磁盘指标", selection: $settings.diskPath) {
                Text("内置系统盘").tag("/System/Volumes/Data")
                ForEach(model.snapshot.volumes.filter(\.external)) { volume in Text(volume.name).tag(volume.path) }
            }
            Toggle("紧凑布局", isOn: $settings.compact)
            HStack { Text("菜单栏最大宽度"); Slider(value: $settings.maximumWidth, in: 120...600, step: 10); Text("\(Int(settings.maximumWidth)) pt").monospacedDigit() }
            Text("空间不足时按上方顺序优先显示，末尾指标收进菜单提示；也会根据屏幕宽度自动收缩。").font(.caption).foregroundStyle(.secondary)
            HStack {
                Toggle("显示第二行标签", isOn: $settings.showLabels)
                Toggle("分隔线", isOn: $settings.separators)
                Text("文字随菜单栏明暗自动适配").font(.caption).foregroundStyle(.secondary)
            }
            Text("CPU 温度为可用 CPU 热区传感器的平均值；SSD 表示所选磁盘的空间使用率。主界面关闭后，菜单栏仍运行。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onChange(of: settings) { _, value in
            do { try value.save() } catch { errorMessage = error.localizedDescription }
        }
        Card(title: "后台常驻与自启动") {
            Toggle("登录时自动启动菜单栏监控", isOn: $loginEnabled)
                .onChange(of: loginEnabled) { _, enabled in
                    Task { @MainActor in
                        do {
                            if enabled { try await MonitorLifecycle.registerLoginItem() }
                            else { try await MonitorLifecycle.loginService.unregister() }
                        } catch { errorMessage = error.localizedDescription }
                        loginStatus = MonitorLifecycle.loginStatus
                        loginEnabled = MonitorLifecycle.loginService.status == .enabled
                    }
                }
            Text(loginStatus).font(.caption).foregroundStyle(.secondary)
            Text("关闭窗口、⌘W 或 ⌘Q 会释放主界面进程，独立菜单栏进程继续工作。通过菜单栏可重新打开主界面；“彻底退出”会停止菜单栏、鼠标工具和归档任务。登录启动时只显示菜单栏。")
                .font(.callout).foregroundStyle(.secondary)
            Button("查看系统登录项设置") { SMAppService.openSystemSettingsLoginItems() }
            if let errorMessage { Text(errorMessage).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginStatus = MonitorLifecycle.loginStatus
            loginEnabled = MonitorLifecycle.loginService.status == .enabled
        }
    }
}
