import SwiftUI
import MiniCareCore
import AppKit

public struct QuickPanelView: View {
    @State private var telemetry = TelemetryStore()
    @State private var tab = 0
    @State private var pinned = false
    @State private var fan = FanPreferences.load()
    @State private var fanRuntime = FanRuntimeState.load()
    @State private var message: String?
    @State private var pendingQuit: ProcessGroup?
    @State private var reclaiming = false
    @State private var showAll = false
    private let open: (String) -> Void
    private let quit: () -> Void
    private let pause: () -> Void
    private let pin: (Bool) -> Void
    private let close: () -> Void
    private let height: CGFloat
    public init(height: CGFloat = 650, open: @escaping (String) -> Void, quit: @escaping () -> Void, pause: @escaping () -> Void, pin: @escaping (Bool) -> Void = { _ in }, close: @escaping () -> Void = {}) {
        self.height = height; self.open = open; self.quit = quit; self.pause = pause; self.pin = pin; self.close = close
    }
    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Text("快速面板").font(.system(size: 15, weight: .semibold))
                Spacer()
                Text(telemetry.snapshot.monitorPaused == true ? "采样暂停" : telemetry.connected ? "实时" : "等待连接").font(.system(size: 11)).foregroundStyle(.secondary)
                Button { pinned.toggle(); pin(pinned) } label: { Image(systemName: pinned ? "pin.fill" : "pin") }
                    .buttonStyle(.borderless).frame(width: 24, height: 24).help(pinned ? "取消固定" : "固定面板").accessibilityLabel(pinned ? "取消固定面板" : "固定面板")
                Menu {
                    Button("状态栏设置…") { open("settings") }
                    Button("暂停 / 恢复指标采样（风扇继续）", action: pause)
                    Divider()
                    Button("彻底退出Cherry blossom", role: .destructive, action: quit)
                } label: { Image(systemName: "ellipsis.circle").frame(width: 24, height: 24) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("设置与退出").accessibilityLabel("设置与退出")
                Button(action: close) { Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)) }
                    .buttonStyle(.borderless).frame(width: 24, height: 24).help("关闭面板，Esc").accessibilityLabel("关闭快速面板")
            }.padding(.horizontal, 20).padding(.top, 17).padding(.bottom, 13)
            Picker("快速面板内容", selection: $tab) {
                Text("概览").tag(0); Text("内存").tag(1); Text("工具").tag(2)
            }.pickerStyle(.segmented).labelsHidden().padding(.horizontal, 20).padding(.bottom, 8)
            if let message {
                HStack(alignment: .top, spacing: 8) {
                    Text(message).font(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    Button { self.message = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("关闭操作提示")
                }.padding(12).background(CareTheme.inset, in: RoundedRectangle(cornerRadius: 10)).padding(.horizontal, 16).padding(.top, 8)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if tab == 1 { cleaning } else if tab == 2 { tools } else { system }
                }.padding(.horizontal, 20).padding(.vertical, 16)
            }.scrollIndicators(.automatic)
            Divider()
            Button { open("overview") } label: {
                HStack { Text("打开主窗口"); Spacer(); Image(systemName: "chevron.right").font(.system(size: 11)) }
                    .font(.system(size: 13, weight: .medium)).padding(.horizontal, 20).frame(height: 48).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
        .frame(width: 380, height: height).careGlass(radius: 20).tint(CareTheme.accent)
        .task(id: tab) { await telemetry.run(includeProcesses: tab == 1, includeHistory: tab == 0) }
        .onReceive(DistributedNotificationCenter.default().publisher(for: FanPreferences.changed)) { _ in fan = .load() }
        .onChange(of: telemetry.snapshot.updated) { _, _ in
            if tab == 0 { fanRuntime = .load() }
        }
        .confirmationDialog(pendingQuit.map { "退出 \($0.name)？" } ?? "退出软件", isPresented: Binding(get: { pendingQuit != nil }, set: { if !$0 { pendingQuit = nil } }), titleVisibility: .visible) {
            if let group = pendingQuit {
                Button("正常退出") { message = ApplicationActions.quit(group); pendingQuit = nil; Task { await telemetry.refreshProcesses() } }
                Button("强制退出（未保存内容会丢失）", role: .destructive) { message = ApplicationActions.quit(group, force: true); pendingQuit = nil; Task { await telemetry.refreshProcesses() } }
            }
            Button("取消", role: .cancel) { pendingQuit = nil }
        } message: { Text("优先正常退出，让软件处理未保存工作。强制退出会丢失尚未保存的内容。") }
    }
    private var cleaning: some View {
        Group {
            VStack(alignment: .leading, spacing: 10) {
                Text("内存占用").font(.system(size: 12)).foregroundStyle(.secondary)
                Text(telemetry.snapshot.memory?.valid == true ? Format.memory(telemetry.snapshot.memoryUsed) : "读取中")
                    .font(.system(size: 37, weight: .medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                HStack {
                    Text("共 \(Format.memory(telemetry.snapshot.memoryTotal))")
                    Text("压力：\(pressureText)")
                }.font(.system(size: 12)).foregroundStyle(.secondary)
            }
            CareMemoryComposition(memory: telemetry.snapshot.memory, total: telemetry.snapshot.memoryTotal)
            VStack(spacing: 8) {
                Button { reclaimMemory() } label: {
                    HStack(spacing: 8) {
                        if reclaiming { ProgressView().controlSize(.small) }
                        Text(reclaiming ? "正在整理…" : "整理内存")
                    }
                }.buttonStyle(CarePrimaryButtonStyle()).disabled(reclaiming || !HelperInstaller.installationSupported)
                Text(HelperInstaller.installationSupported ? "压力正常时无需整理；不关闭应用" : "当前构建只读，系统自动管理内存").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 12) {
                HStack { Text("软件内存").font(.system(size: 13, weight: .semibold)); Spacer(); Text("按应用合计").font(.system(size: 11)).foregroundStyle(.secondary) }
                ProcessRows(snapshot: telemetry.processes, limit: showAll ? 100 : 3, compact: true,
                            unavailableMessage: telemetry.snapshot.monitorPaused == true ? "采样已暂停，恢复后显示软件排行" : !telemetry.connected ? "等待监控连接后读取软件排行" : nil, onTerminate: { group in
                    if ApplicationActions.canQuit(group) { pendingQuit = group }
                    else { message = "该应用已经退出，或属于受保护的系统组件。" }
                })
                Button(showAll ? "收起软件列表" : "查看全部软件") { showAll.toggle() }
                    .font(.system(size: 12)).buttonStyle(.plain).foregroundStyle(.secondary)
            }

        }
    }
    private var pressureText: String {
        telemetry.snapshot.memory?.pressure.map { $0 >= 4 ? "较高" : $0 >= 2 ? "升高" : "正常" } ?? "未知"
    }
    private func reclaimMemory() {
        reclaiming = true; telemetry.clearPresentationCache()
        Task {
            let result = await MemoryReclaimer.reclaim()
            reclaiming = false
            guard result.privileged else { message = result.message; return }
            let delta = result.reclaimed
            message = "内存占用：\(Format.memory(result.before)) → \(Format.memory(result.after))。\n"
                + (delta > 0 ? "观测下降 \(Format.memory(UInt64(delta)))。" : "未观测到占用下降；系统会自行管理可回收缓存。")
                + "\n" + (result.privileged ? "已请求系统回收可丢弃缓存，没有关闭软件或制造内存压力。数据也受同期应用活动影响。" : "已整理管家自身空闲分配页。系统缓存回收需要先在主窗口安装权限助手。")
        }
    }
    private var system: some View {
        Group {
            HStack(spacing: 10) {
                summaryTile("CPU", value: telemetry.snapshot.cpuReady ? String(format: "%.1f%%", telemetry.snapshot.cpu) : "采样中", symbol: "cpu")
                summaryTile("GPU", value: telemetry.snapshot.gpu.map { String(format: "%.0f%%", $0) } ?? "—", symbol: "square.3.layers.3d")
            }
            HStack(spacing: 0) {
                panelMetric(telemetry.snapshot.temperature.map { "\(Int($0.rounded()))°C" } ?? "—", label: "CPU 温度")
                Divider().frame(height: 35)
                panelMetric(telemetry.snapshot.fanRPM.map { "\(Int($0.rounded()))" } ?? "—", label: "风扇 RPM")
                Divider().frame(height: 35)
                panelMetric(telemetry.snapshot.volumes.first(where: { !$0.external }).map { "\(Int($0.usedFraction * 100))%" } ?? "—", label: "内置盘占用")
            }.padding(.vertical, 6)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("散热方案").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Button("详细设置") { open("fans") }.font(.caption).buttonStyle(.borderless)
                }
                Picker("散热方案", selection: Binding(get: { fan.mode }, set: saveFanMode)) {
                    Text("系统自动").tag("auto")
                    Text("温度曲线").tag("curve")
                    if fan.mode == "fixed" { Text("固定转速").tag("fixed") }
                }.pickerStyle(.segmented).labelsHidden().disabled(!HelperInstaller.installationSupported)
                Text(telemetry.connected ? fanRuntime.detail : "上次记录：\(fanRuntime.detail)").font(.caption2).foregroundStyle(.secondary)
            }
            HStack {
                Label(telemetry.snapshot.monitorPaused == true ? "采样已暂停" : "指标采样", systemImage: "waveform.path.ecg")
                Spacer()
                Button(telemetry.snapshot.monitorPaused == true ? "恢复" : "暂停", action: pause).buttonStyle(.bordered)
            }.font(.callout)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(telemetry.snapshot.networkReady == true ? Format.rate(telemetry.snapshot.upload) : "—", systemImage: "arrow.up").foregroundStyle(CareTheme.secondarySeries)
                    Spacer()
                    Label(telemetry.snapshot.networkReady == true ? Format.rate(telemetry.snapshot.download) : "—", systemImage: "arrow.down").foregroundStyle(CareTheme.accent)
                }.font(.system(size: 12, weight: .medium)).monospacedDigit()
                CareNetworkChart(history: telemetry.history, compact: true)
                Text("展开后记录网速趋势，en 接口合计").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Divider()
            DisclosureGroup("存储设备（\(telemetry.snapshot.volumes.count)）") {
                VStack(alignment: .leading, spacing: 14) {
                    if telemetry.snapshot.volumes.isEmpty { Text("正在读取磁盘…").font(.caption).foregroundStyle(.secondary) }
                    ForEach(telemetry.snapshot.volumes) { disk in panelDisk(disk) }
                    Button("在主窗口查看详情") { open("details") }.font(.caption).buttonStyle(.borderless)
                }.padding(.top, 10)
            }.font(.callout)
            if let memory = telemetry.snapshot.memory {
                HStack {
                    Text("内存压力").font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                    Text(memory.pressure.map { $0 >= 4 ? "较高" : $0 >= 2 ? "升高" : "正常" } ?? "不可用")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(memory.pressure.map { $0 >= 2 } == true ? Color.orange : Color.primary)
                }
            }
        }
    }
    private func saveFanMode(_ mode: String) {
        var value = fan; value.mode = mode
        if mode == "curve" { value.sensor = "MAX" }
        do { try value.save(); fan = .load(); message = "散热方案已保存，正在等待硬件确认。" }
        catch { message = error.localizedDescription }
    }
    private var tools: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("直接在这里完成").font(.headline)
            toolButton("复制本机状态", symbol: "doc.on.doc") {
                let value = telemetry.snapshot
                copy("CPU \(value.cpuReady ? "\(Int(value.cpu))%" : "—") · 内存 \(value.memory?.valid == true ? Format.memory(value.memoryUsed) : "—") / \(Format.memory(value.memoryTotal)) · 温度 \(value.temperature.map { String(format: "%.0f°C", $0) } ?? "—")")
            }
            toolButton("剪贴板转为纯文本", symbol: "textformat") {
                guard let text = NSPasteboard.general.string(forType: .string) else { message = "剪贴板中没有文本。"; return }
                copy(text)
            }
            toolButton("去除文本首尾空白", symbol: "text.alignleft") {
                guard let text = NSPasteboard.general.string(forType: .string) else { message = "剪贴板中没有文本。"; return }
                copy(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            toolButton("打开下载文件夹", symbol: "folder", opensWindow: true) {
                NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads"))
            }
            toolButton("压缩与解压", symbol: "doc.zipper", opensWindow: true) {
                if let url = URL(string: "cherry-tools://tool/archives") { NSWorkspace.shared.open(url) }
            }
            Divider()
            Text("管理").font(.headline)
            Button { open("development") } label: { Label("开发环境与版本更新", systemImage: "terminal") }.buttonStyle(.borderless)
            Button { open("cleanup") } label: { Label("垃圾扫描与清理", systemImage: "sparkles") }.buttonStyle(.borderless)
            Text("应用退出与内存整理在“内存”中操作；散热和采样开关在“概览”中操作。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
    private func toolButton(_ title: String, symbol: String, opensWindow: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack { Label(title, systemImage: symbol); Spacer(); if opensWindow { Image(systemName: "arrow.up.forward").font(.caption2).foregroundStyle(.tertiary) } }
                .font(.callout).padding(12).contentShape(Rectangle())
        }.buttonStyle(.plain).background(CareTheme.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
    }
    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(text, forType: .string) { message = "已复制到剪贴板。" }
        else { message = "无法写入剪贴板，请重试。" }
    }
    private func panelDisk(_ disk: VolumeInfo) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 9) {
                Image(systemName: disk.external ? "externaldrive" : "internaldrive").font(.system(size: 18)).foregroundStyle(CareTheme.accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text(disk.name).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    Text("可用 \(Format.bytes(disk.free)) / \(Format.bytes(disk.total))").font(.system(size: 10)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 2)
                Text("\(Int(disk.usedFraction * 100))%").font(.system(size: 12, weight: .medium)).monospacedDigit()
            }
            ProgressView(value: min(1, max(0, disk.usedFraction))).tint(CareTheme.accent)
                .accessibilityLabel("\(disk.name)占用")
            if let rate = telemetry.snapshot.diskRates[disk.physicalDisk] {
                HStack {
                    Text("读 \(Format.rate(rate.read))")
                    Spacer()
                    Text("写 \(Format.rate(rate.write))")
                }.font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary)
            } else { Text("读写速率不可用").font(.system(size: 10)).foregroundStyle(.secondary) }
            if disk.external { Text("\(disk.connection) · \(disk.smart == "Not Supported" ? "桥接未提供 SMART" : "SMART：" + disk.smart)").font(.system(size: 10)).foregroundStyle(.secondary) }
        }.accessibilityElement(children: .combine)
    }
    private func panelMetric(_ value: String, label: String) -> some View {
        VStack(spacing: 7) {
            Text(value).font(.system(size: 23, weight: .medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity).accessibilityElement(children: .combine)
    }
    private func summaryTile(_ title: String, value: String, symbol: String) -> some View {
        HStack(spacing: 10) {
            CareSymbol(symbol, size: 14)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
                Text(value).font(.system(size: 14, weight: .semibold)).monospacedDigit()
            }
            Spacer(minLength: 0)
        }.padding(10).background(CareTheme.inset.opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
    }
    private func quickAction(_ title: String, symbol: String, page: String) -> some View {
        Button { open(page) } label: {
            HStack(spacing: 7) { Image(systemName: symbol); Text(title); Spacer(); Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)) }
                .font(.system(size: 11, weight: .medium)).padding(11).frame(maxWidth: .infinity)
                .background(CareTheme.inset, in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(.plain)
    }
}
