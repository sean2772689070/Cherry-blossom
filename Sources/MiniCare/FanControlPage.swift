import SwiftUI
import Charts
import AppKit
import ServiceManagement
import MiniCareCore
import MiniCareUI

struct FanControlPage: View {
    @EnvironmentObject private var model: AppModel
    @State private var preferences = FanPreferences.load()
    @State private var message: String?
    @State private var busy = false
    @State private var helperStatus = HelperInstaller.status
    @State private var helperOnline = false
    @State private var confirm = false
    @State private var actual: FanStatus?
    @State private var runtime = FanRuntimeState.load()
    @State private var saved = FanPreferences.load()
    @State private var response: [FanResponsePoint] = []
    @State private var refreshing = false
    var body: some View {
        PageHeading(title: "风扇与散热", subtitle: "按最热 CPU 热区调速，自定义目标最高 4200 RPM。")
        CareNotice(message: $message)
        Card(title: "当前控制状态") {
            LabeledContent("已保存方案", value: saved.title)
            LabeledContent("实际控制者", value: helperOnline ? actual?.controller ?? "状态不可用" : "助手未连接，等待系统保护")
            LabeledContent("目标转速", value: actual?.policy == 0 ? "由系统或当前控制器决定" : actual?.target.map { "\(Int($0)) RPM" } ?? "不可用")
            Text(controlDetail).font(.callout)
            if let issue = FanPreferences.loadIssue { Text(issue).font(.caption).foregroundStyle(.orange) }
            if let actual {
                Text(actual.reasonText + (actual.event.map { " · " + $0.formatted(date: .omitted, time: .standard) } ?? "")).font(.caption).foregroundStyle(.secondary)
                if actual.version < 9 {
                    Text("权限助手需要更新，新算法与 4200 RPM 上限尚未启用。").foregroundStyle(.orange)
                    Button("更新 / 授权助手") { install() }.disabled(busy || !HelperInstaller.installationSupported)
                }
            }
            if let fallback = runtime.lastFallback {
                Text("最近保护回退：\(fallback)\(runtime.fallbackDate.map { " · " + $0.formatted() } ?? "")").font(.caption).foregroundStyle(.secondary)
            }
            Text("登录自启动：\(MonitorLifecycle.loginStatus)。重启登录后恢复保存方案；系统保护接管后，实际转速由 macOS 决定。")
                .font(.caption).foregroundStyle(.secondary)
        }
        HStack(spacing: 14) {
            MetricCard(title: "实际转速", value: model.snapshot.fanRPM.map { String(format: "%.0f RPM", $0) } ?? "不可用", detail: "当前模式：\(model.snapshot.fanMode ?? "不可用")", icon: "fan", color: CareTheme.accent)
            MetricCard(title: "自定义转速范围", value: "\(Int(minRPM))–\(Int(maxRPM))", detail: "RPM · 硬件报告范围 \(hardwareRange)，自定义目标最多 4200", icon: "slider.horizontal.3", color: CareTheme.accent)
        }
        Card(title: "权限助手") {
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text(helperOnline ? "签名权限助手已连接" : helperStatus).font(.headline)
                    Text("仅接受Cherry blossom签名进程与当前登录用户；提供风扇写入与可丢弃缓存回收。助手自动空闲等待，不做全盘扫描。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !helperOnline && HelperInstaller.installationSupported {
                    Button("安装 / 授权助手") { install() }.buttonStyle(.borderedProminent).disabled(busy)
                    Button("系统授权设置") { SMAppService.openSystemSettingsLoginItems() }
                }
            }
            if !HelperInstaller.installationSupported { Text(HelperInstaller.unavailableReason).font(.callout).foregroundStyle(.secondary) }
        }
        Card(title: "风扇控制方案") {
            Picker("控制方式", selection: $preferences.mode) {
                Text("系统自动").tag("auto")
                Text("固定转速").tag("fixed")
                Text("按温度调速").tag("curve")
            }.pickerStyle(.segmented).disabled(busy || !HelperInstaller.installationSupported)
            if preferences.mode == "fixed" {
                HStack {
                    Text("目标转速")
                    Slider(value: $preferences.rpm, in: minRPM...maxRPM, step: 100)
                    Text("\(Int(preferences.rpm)) RPM").font(.headline.monospacedDigit()).frame(width: 105, alignment: .trailing)
                }
                Text("仅接受硬件最低转速至 4200 RPM。任一 CPU 热区达到 85°C 时交还系统自动控制。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if preferences.mode == "curve" {
                HStack {
                    Button("标准曲线 · 45–75°C") { preferences.start = 45; preferences.end = 75 }
                    Button("提前散热 · 40–65°C") { preferences.start = 40; preferences.end = 65 }
                }.disabled(busy)
                Text("曲线起点只修改待应用参数；提前散热会更早升速，未承诺静音或性能提升。请结合下方响应核对。").font(.caption).foregroundStyle(.secondary)
                Text("温度来源：所有可用 CPU 热区中的最高值").font(.callout)
                HStack {
                    Stepper("开始升速 \(Int(preferences.start))°C", value: $preferences.start, in: 30...65, step: 1)
                    Spacer()
                    Stepper("达到 4200 RPM · \(Int(preferences.end))°C", value: $preferences.end, in: 50...80, step: 1)
                }
                Text("温差至少 10°C；升速最多 400 RPM/秒。降温采用 1.5°C 迟滞、8 秒等待和低通平滑，降速最多 80 RPM/秒；达到上限温度立即请求 4200 RPM。温度异常或心跳中断超过 15 秒时交还系统。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Label("让 macOS 根据整机散热需要控制风扇。", systemImage: "checkmark.shield").foregroundStyle(CareTheme.accent)
            }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("立即恢复系统自动") { Task { await apply(automatic: true) } }.disabled(busy || !helperOnline)
                Button("应用方案") { confirm = true }.buttonStyle(.borderedProminent).disabled(busy || !helperOnline || preferences.mode != "auto" && (actual?.version ?? 0 < 9 || actual?.supported != true) || preferences.mode == "curve" && preferences.end - preferences.start < 10)
            }
        }
        Card(title: "最近风扇响应") {
            Text("仅在页面打开且可见时记录，最多 60 点；用实际转速与目标对照，不能据此判断噪声水平。").font(.caption).foregroundStyle(.secondary)
            if response.count > 1 {
                Chart(response) { point in
                    if let target = point.target { LineMark(x: .value("时间", point.date), y: .value("RPM", target)).foregroundStyle(by: .value("读数", "目标")) }
                    if let rpm = point.rpm { LineMark(x: .value("时间", point.date), y: .value("RPM", rpm)).foregroundStyle(by: .value("读数", "实际")) }
                }.chartYScale(domain: 0...max(5000, model.snapshot.fanMaxRPM ?? 5000)).frame(height: 140)
            } else { Text("等待两次状态读数…").font(.caption).foregroundStyle(.secondary) }
            if let hottest = model.snapshot.controlTemperature { Text("当前最热 CPU 热区 \(hottest, specifier: "%.1f")°C · 概览显示平均温度").font(.caption) }
        }
        Card(title: "采样与保护") {
            DisclosureGroup("查看硬件与保护详情") {
            Text("风扇数量以硬件报告为准，未知机型只读。目标与实际转速不同步时，请等待风扇稳定后比较。CPU 温度使用已知热区原始值，不将平均值当作整机最高温度。")
            Text("彻底退出管家、睡眠、权限助手正常停止或失去监控心跳超过 15 秒时，恢复系统自动。强制结束权限助手可能绕过恢复逻辑；需要时点“立即恢复系统自动”。")
                .foregroundStyle(.secondary)
            }
        }.font(.callout)
        .task {
            while !Task.isCancelled {
                if NSApp.windows.contains(where: { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) }) { await refreshHelper() }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await refreshHelper() } }
        .confirmationDialog("应用风扇控制方案？", isPresented: $confirm, titleVisibility: .visible) {
            Button("应用") { Task { await apply() } }
            Button("取消", role: .cancel) {}
        } message: { Text("将切换至\(preferences.mode == "fixed" ? "固定转速" : preferences.mode == "curve" ? "按温度调速" : "系统自动")。请先退出 Macs Fan Control，避免两个软件同时控制。") }
    }
    private var minRPM: Double { max(500, model.snapshot.fanMinRPM ?? 1000) }
    private var controlDetail: String {
        guard helperOnline, let actual else { return "权限助手未连接；请检查助手与菜单栏组件。" }
        if actual.version < 9 { return "新算法尚未启用，请更新权限助手。" }
        let expected = saved.mode == "curve" ? 2 : saved.mode == "fixed" ? 1 : 0
        if actual.policy != expected || (expected > 0 && actual.mode == "auto") {
            return actual.policy <= 0 ? "当前已交还系统：\(actual.reasonText)。检查后可重新应用保存方案。" : "实际控制状态与保存方案不同，请核对后重新应用。"
        }
        return runtime.detail
    }
    private var maxRPM: Double { max(minRPM, min(FanPreferences.maximumRPM, model.snapshot.fanMaxRPM ?? FanPreferences.maximumRPM)) }
    private var hardwareRange: String {
        guard let minimum = model.snapshot.fanMinRPM, let maximum = model.snapshot.fanMaxRPM else { return "不可用" }
        return "\(Int(minimum))–\(Int(maximum))"
    }
    private func refreshHelper() async {
        guard !refreshing else { return }; refreshing = true; defer { refreshing = false }
        helperStatus = HelperInstaller.status
        let result = await Task.detached {
            HelperInstaller.installationSupported ? PrivilegedOperations.request("STATUS") : PrivilegedResult(ok: false, message: HelperInstaller.unavailableReason, raw: "")
        }.value
        helperOnline = result.ok
        actual = FanStatus(result.raw)
        response.append(FanResponsePoint(date: Date(), rpm: model.snapshot.fanRPM, target: actual?.target))
        if response.count > 60 { response.removeFirst(response.count - 60) }
        runtime = FanRuntimeState.load(); saved = FanPreferences.load()
    }
    private func install() {
        do { try HelperInstaller.install(); helperStatus = HelperInstaller.status }
        catch { message = error.localizedDescription }
        Task { await refreshHelper() }
    }
    private func apply(automatic: Bool = false) async {
        if !automatic, NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == "com.crystalidea.macsfancontrol" }) {
            message = "请先退出 Macs Fan Control，再由管家接管风扇。"; return
        }
        var value = preferences
        if automatic { value.mode = "auto" }
        value.rpm = min(maxRPM, max(minRPM, value.rpm))
        busy = true
        defer { busy = false }
        do {
            if automatic {
                let result = await Task.detached { PrivilegedOperations.request("FAN AUTO", timeout: 12) }.value
                guard result.ok else { message = "未确认系统接管：" + result.message; return }
            }
            try value.save()
            let revision = FanPreferences.load().revision
            preferences = value
            await MonitorLifecycle.startMonitor()
            for _ in 0..<60 {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                let state = FanRuntimeState.load()
                if state.appliedRevision == revision && ["active", "automatic"].contains(state.phase) {
                    await refreshHelper(); message = "已确认\(value.title)生效。实际转速需要几秒稳定。"; return
                }
            }
            await refreshHelper()
            message = "方案已保存，尚未确认生效：" + runtime.detail + "。请检查菜单栏和权限助手。"
        } catch { message = "保存方案失败：" + error.localizedDescription }
    }
}

private struct FanResponsePoint: Identifiable {
    var id: Date { date }
    let date: Date
    let rpm: Double?
    let target: Double?
}
