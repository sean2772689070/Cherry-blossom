import SwiftUI
import MiniCareCore
import AppKit

public struct QuickPanelView: View {
    @State private var telemetry = TelemetryStore()
    @State private var tab = 0
    @State private var message: String?
    @State private var pendingQuit: ProcessGroup?
    @State private var reclaiming = false
    @State private var showAll = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let open: (String) -> Void
    private let quit: () -> Void
    private let pause: () -> Void
    public init(open: @escaping (String) -> Void, quit: @escaping () -> Void, pause: @escaping () -> Void) { self.open = open; self.quit = quit; self.pause = pause }
    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                CareBrand(size: 34)
                Text("Cherry blossom").font(.system(size: 14, weight: .semibold))
                Spacer()
                Text(telemetry.snapshot.monitorPaused == true ? "采样暂停" : telemetry.connected ? "实时" : "等待连接").font(.system(size: 11)).foregroundStyle(.secondary)
                Menu {
                    Button("状态栏设置…") { open("settings") }
                    Button("暂停 / 恢复指标采样（风扇继续）", action: pause)
                    Divider()
                    Button("彻底退出Cherry blossom", role: .destructive, action: quit)
                } label: { Image(systemName: "ellipsis.circle").frame(width: 24, height: 24) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("设置与退出")
            }.padding(.horizontal, 20).padding(.top, 17).padding(.bottom, 13)
            Picker("快速面板内容", selection: $tab) {
                Text("内存").tag(0); Text("系统").tag(1)
            }.pickerStyle(.segmented).labelsHidden().padding(.horizontal, 20).padding(.bottom, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if tab == 0 { cleaning } else { system }
                }.padding(.horizontal, 20).padding(.vertical, 16)
            }.scrollIndicators(.hidden)
            Divider()
            Button { open("overview") } label: {
                HStack { Text("打开主窗口"); Spacer(); Image(systemName: "chevron.right").font(.system(size: 11)) }
                    .font(.system(size: 13, weight: .medium)).padding(.horizontal, 20).frame(height: 48).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
        .frame(width: 360, height: 650).background(CareTheme.canvas).tint(CareTheme.accent)
        .task(id: tab) { await telemetry.run(includeProcesses: tab == 0) }
        .alert("操作结果", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("知道了") { message = nil }
        } message: { Text(message ?? "") }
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
                    .contentTransition(.numericText()).animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: telemetry.snapshot.memoryUsed)
                HStack {
                    Text("共 \(Format.memory(telemetry.snapshot.memoryTotal))")
                    Text("压力\(pressureText)")
                }.font(.system(size: 12)).foregroundStyle(.secondary)
            }
            CareMemoryComposition(memory: telemetry.snapshot.memory, total: telemetry.snapshot.memoryTotal)
            VStack(spacing: 8) {
                Button { reclaimMemory() } label: {
                    HStack(spacing: 8) {
                        if reclaiming { ProgressView().controlSize(.small) }
                        Text(reclaiming ? "正在整理…" : "整理内存")
                    }
                }.buttonStyle(CarePrimaryButtonStyle()).disabled(reclaiming)
                Text("压力正常时无需整理；不关闭应用").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 12) {
                HStack { Text("软件内存").font(.system(size: 13, weight: .semibold)); Spacer(); Text("按应用合计").font(.system(size: 11)).foregroundStyle(.secondary) }
                ProcessRows(snapshot: telemetry.processes, limit: showAll ? 100 : 3, compact: true, onTerminate: { group in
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
            HStack(spacing: 0) {
                panelMetric(telemetry.snapshot.temperature.map { "\(Int($0.rounded()))°C" } ?? "—", label: "CPU 温度")
                Divider().frame(height: 35)
                panelMetric(telemetry.snapshot.fanRPM.map { "\(Int($0.rounded()))" } ?? "—", label: "风扇 RPM")
                Divider().frame(height: 35)
                panelMetric(telemetry.snapshot.volumes.first(where: { !$0.external }).map { "\(Int($0.usedFraction * 100))%" } ?? "—", label: "内置盘占用")
            }.padding(.vertical, 6)
            Button { open("fans") } label: { Label("风扇控制", systemImage: "fan") }.buttonStyle(.plain).foregroundStyle(CareTheme.accent).font(.caption)
            Divider()
            VStack(alignment: .leading, spacing: 13) {
                HStack {
                    Text("存储设备").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Button("详情") { open("details") }.buttonStyle(.plain).foregroundStyle(CareTheme.accent).font(.system(size: 11))
                }
                if telemetry.snapshot.volumes.isEmpty { Text("正在读取磁盘…").font(.caption).foregroundStyle(.secondary) }
                ForEach(telemetry.snapshot.volumes) { disk in panelDisk(disk) }
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(Format.rate(telemetry.snapshot.upload), systemImage: "arrow.up").foregroundStyle(CareTheme.secondarySeries)
                    Spacer()
                    Label(Format.rate(telemetry.snapshot.download), systemImage: "arrow.down").foregroundStyle(CareTheme.accent)
                }.font(.system(size: 12, weight: .medium)).monospacedDigit()
                CareNetworkChart(history: telemetry.history, compact: true)
                    .overlay {
                        if telemetry.history.count < 2 { Text("下一次采样后显示趋势").font(.system(size: 11)).foregroundStyle(.secondary) }
                    }
                Text("展开后记录网速趋势，en 接口合计").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Divider()
            HStack(spacing: 10) {
                summaryTile("CPU", value: telemetry.snapshot.cpuReady ? String(format: "%.1f%%", telemetry.snapshot.cpu) : "采样中", symbol: "cpu")
                summaryTile("GPU", value: telemetry.snapshot.gpu.map { String(format: "%.0f%%", $0) } ?? "—", symbol: "square.3.layers.3d")
            }
            if let memory = telemetry.snapshot.memory {
                HStack {
                    Text("内存压力").font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                    Text(memory.pressure.map { $0 >= 4 ? "较高" : $0 >= 2 ? "升高" : "正常" } ?? "不可用")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(memory.pressure.map { $0 >= 2 } == true ? CareTheme.secondarySeries : CareTheme.accent)
                }
            }
        }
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
            ProgressView(value: disk.usedFraction).tint(CareTheme.accent)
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
        }.frame(maxWidth: .infinity)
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
