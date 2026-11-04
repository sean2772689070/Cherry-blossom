import SwiftUI
import AppKit
import MiniCareCore
import MiniCareUI

struct OverviewPage: View {
    @EnvironmentObject private var model: AppModel
    @State private var showSources = false
    @State private var processes: ProcessSnapshot?
    @State private var sampler = ProcessSampler()
    @State private var settings = MonitorSettings.load()
    private var profile: MachineProfile { model.profile }
    private var isLive: Bool { model.monitoring && model.connected && model.snapshot.cpuReady }
    var body: some View {
        HStack(alignment: .top) {
            PageHeading(title: "本机概览", subtitle: "\(profile.chip) · \(Format.memory(profile.memory)) · 采样间隔 \(Int(model.snapshot.sampleInterval ?? settings.interval)) 秒")
            Spacer()
            Label(!model.monitoring ? "显示已暂停" : model.snapshot.monitorPaused == true ? "监控已暂停" : isLive ? "实时监控" : "等待更新", systemImage: !model.monitoring || model.snapshot.monitorPaused == true ? "pause.circle" : isLive ? "circle.fill" : "clock")
                .font(.system(size: 11, weight: .medium)).foregroundStyle(isLive ? CareTheme.accent : Color.secondary)
                .padding(.vertical, 7)
        }
        HStack {
            Picker("显示内容", selection: $model.showHardwareDetails) {
                Text("运行状态").tag(false); Text("硬件与进程").tag(true)
            }.pickerStyle(.segmented).frame(width: 240)
            Spacer()
            Button { showSources = true } label: { Label("数据来源", systemImage: "info.circle") }.buttonStyle(.borderless).font(.caption)
            Text(model.snapshot.updated, style: .time).font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        if !model.monitoring || !model.connected {
            Text(!model.monitoring ? "主窗口数据刷新已关闭，以下保留最近读数。可在“本机定制”中恢复。" : model.snapshot.monitorPaused == true ? "指标采样已暂停，风扇控制继续。以下为暂停前的数据。" : "监控连接尚未就绪或快照已过期，以下保留最近读数。")
                .font(.callout).foregroundStyle(.secondary)
        }
        if let issues = model.snapshot.metricIssues, !issues.isEmpty {
            DisclosureGroup("部分读数尚不可用") {
                ForEach(issues.keys.sorted(), id: \.self) { key in Text(issues[key] ?? "").font(.caption).foregroundStyle(.secondary) }
            }
        }
        if model.showHardwareDetails { hardware } else { summary }
        if !model.attention.isEmpty {
            Card(title: "需要留意") {
                ForEach(model.attention, id: \.self) { Text($0).font(.callout) }
                HStack {
                    if model.attention.contains(where: { $0.contains("内存压力") }) { Button("查看应用排行") { model.showHardwareDetails = true } }
                    if model.attention.contains(where: { $0.contains("内置盘") }) {
                        Button("分析下载目录") {
                            model.startScan(FileServices.home.appendingPathComponent("Downloads"))
                            DistributedNotificationCenter.default().postNotificationName(Notification.Name("local.sean.MiniCare.showPage"), object: "storage", userInfo: nil, deliverImmediately: true)
                        }
                    }
                }
                Text("依据系统内存压力与卷容量连续采样 · \(model.snapshot.updated.formatted(date: .omitted, time: .standard))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        Color.clear.frame(height: 0).sheet(isPresented: $showSources) { DataSourcesView(snapshot: model.snapshot) }
        HStack {
            Label("存储设备", systemImage: "externaldrive").font(.system(size: 16, weight: .semibold))
            Spacer()
            Button { Task { await model.refresh(forceVolumes: true) } } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.borderless).help("刷新存储设备").accessibilityLabel("刷新存储设备")
        }
        if let issue = model.snapshot.volumeIssue { Text(issue).font(.caption).foregroundStyle(.secondary) }
        if let updated = model.snapshot.volumesUpdated { Text("磁盘更新于 " + updated.formatted(date: .omitted, time: .standard)).font(.caption).foregroundStyle(.secondary) }
        ForEach(model.snapshot.volumes) { volume in VolumeCard(volume: volume, rate: model.snapshot.diskRates[volume.physicalDisk]) }
        Text("数据只在本机处理。主窗口关闭后，独立菜单栏监控继续运行。")
            .font(.caption2).foregroundStyle(.secondary)
            .task(id: model.showHardwareDetails && model.monitoring) {
                guard model.showHardwareDetails && model.monitoring else { processes = nil; await sampler.reset(); return }
                while !Task.isCancelled {
                    if model.snapshot.monitorPaused != true && NSApp.windows.contains(where: { $0.isVisible && $0.occlusionState.contains(.visible) && !$0.isMiniaturized }) {
                        let value = await sampler.sample()
                        guard !Task.isCancelled else { await sampler.reset(); return }
                        processes = value
                    } else { processes = nil; await sampler.reset() }
                    do { try await Task.sleep(for: .seconds(2)) } catch { await sampler.reset(); return }
                }
            }
            .onReceive(DistributedNotificationCenter.default().publisher(for: MonitorSettings.changedNotification)) { _ in settings = MonitorSettings.load() }
            .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("local.sean.MiniCare.showPage"))) { note in
                if note.object as? String == "details" { model.showHardwareDetails = true }
            }
    }
    private var summary: some View {
        Group {
            HStack(spacing: 14) {
                summaryMetric("CPU 使用率", value: model.snapshot.cpuReady ? String(format: "%.1f%%", model.snapshot.cpu) : "—", subtitle: "\(profile.cores) 核心 · \(profile.performanceCores) 性能 + \(profile.efficiencyCores) 能效", symbol: "cpu", fraction: model.snapshot.cpu / 100)
                summaryMetric("GPU 使用率", value: model.snapshot.gpu.map { String(format: "%.0f%%", $0) } ?? "—", subtitle: "Apple 图形驱动统计", symbol: "square.3.layers.3d", fraction: (model.snapshot.gpu ?? 0) / 100)
                summaryMetric("内存占用", value: model.snapshot.memory?.valid == true ? Format.memory(model.snapshot.memoryUsed) : "不可用", subtitle: model.snapshot.memory?.valid == true ? "\(Int(model.snapshot.memoryFraction * 100))% 已用 · 共 \(Format.memory(model.snapshot.memoryTotal))" : "等待读数 · 共 \(Format.memory(model.snapshot.memoryTotal))", symbol: "memorychip", fraction: model.snapshot.memoryFraction)
            }
            VStack(alignment: .leading, spacing: 12) {
                Divider()
                HStack { Text("CPU 使用率").font(.system(size: 14, weight: .semibold)); Spacer(); Text(model.history.first.map { "最近 \(max(1, Int(model.snapshot.updated.timeIntervalSince($0.date)))) 秒" } ?? "等待采样").font(.system(size: 11)).foregroundStyle(.secondary) }
                if model.history.count > 1 { CareCPUChart(history: model.history) }
                else { chartLoading }
            }
            HStack(spacing: 22) {
                Label {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("风扇").font(.system(size: 11)).foregroundStyle(.secondary)
                        Text(model.snapshot.fanRPM.map { String(format: "%.0f RPM", $0) } ?? "不可用").font(.system(size: 17, weight: .medium)).monospacedDigit()
                    }
                } icon: { CareSymbol("fan", size: 19) }
                VStack(alignment: .leading, spacing: 5) {
                    Text("CPU 温度").font(.system(size: 11)).foregroundStyle(.secondary)
                    Text(model.snapshot.temperature.map { String(format: "%.1f°C", $0) } ?? "不可用").font(.system(size: 17, weight: .medium)).monospacedDigit()
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 5) {
                    Text("网络速度").font(.system(size: 11)).foregroundStyle(.secondary)
                    HStack(spacing: 12) {
                        Label(model.snapshot.networkReady == true ? Format.rate(model.snapshot.upload) : "—", systemImage: "arrow.up")
                        Label(model.snapshot.networkReady == true ? Format.rate(model.snapshot.download) : "—", systemImage: "arrow.down")
                    }.font(.system(size: 12, weight: .medium)).monospacedDigit()
                }
            }.padding(.vertical, 14).overlay(alignment: .top) { Divider() }.overlay(alignment: .bottom) { Divider() }

        }
    }
    private var hardware: some View {
        Group {
            Card(title: "硬件信息") {
                HStack(alignment: .top, spacing: 24) {
                    CareSymbol("macmini", size: 40)
                    VStack(alignment: .leading, spacing: 9) {
                        Text(profile.chip + " · " + profile.model).font(.title3.weight(.semibold))
                        Text("\(profile.model) · \(profile.operatingSystem)").foregroundStyle(.secondary)
                        Text("\(profile.cores) 核心（\(profile.performanceCores) 性能 / \(profile.efficiencyCores) 能效） · 统一内存 \(Format.memory(profile.memory))").font(.callout)
                    }
                    Spacer()
                }
                if let cores = model.snapshot.coreUsage {
                    Divider()
                    HStack(alignment: .bottom, spacing: 9) {
                        ForEach(Array(cores.enumerated()), id: \.offset) { index, usage in
                            VStack(spacing: 6) {
                                Text("\(Int(usage.rounded()))%").font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary)
                                GeometryReader { proxy in
                                    RoundedRectangle(cornerRadius: 4).fill(CareTheme.inset)
                                    RoundedRectangle(cornerRadius: 4).fill(CareTheme.accent.opacity(0.7)).frame(height: max(2, proxy.size.height * usage / 100)).frame(maxHeight: .infinity, alignment: .bottom)
                                }.frame(height: 48)
                                Text("核 \(index + 1)").font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Text("每核心忙碌率；核心编号按系统返回顺序，未推测性能核映射。").font(.caption2).foregroundStyle(.secondary)
                }
            }
            HStack(alignment: .top, spacing: 14) {
                Card(title: "内存详情") {
                    if let memory = model.snapshot.memory, memory.valid {
                        detailRow("应用内存", value: Format.memory(memory.app))
                        detailRow("有线内存", value: Format.memory(memory.wired))
                        detailRow("压缩内存", value: Format.memory(memory.compressed))
                        Divider()
                        detailRow("文件缓存", value: Format.memory(memory.cached))
                        detailRow("空闲页", value: Format.memory(memory.free))
                        detailRow("交换空间", value: Format.memory(model.snapshot.swapUsed))
                        Text("占用 = 应用 + 有线 + 压缩；文件缓存可回收，单独展示。").font(.caption2).foregroundStyle(.secondary)
                    } else { Text("正在读取…").foregroundStyle(.secondary) }
                }
                Card(title: "温度传感器") {
                    ForEach(model.snapshot.thermalReadings ?? []) { reading in
                        detailRow(reading.key, value: String(format: "%.1f°C", reading.celsius))
                    }
                    if let hottest = model.snapshot.controlTemperature { detailRow("最热 CPU 热区 · 风扇控制来源", value: String(format: "%.1f°C", hottest)) }
                    Text("CPU 热区可读传感器 · 显示原始 SMC 键名。概览采用平均值，不将未知传感器猜测为 SSD 或 GPU。").font(.caption2).foregroundStyle(.secondary)
                }
            }
            Card(title: "风扇硬件明细") {
                detailRow("控制模式 · F0Md", value: model.snapshot.fanMode ?? "不可用")
                detailRow("目标转速 · F0Tg", value: model.snapshot.fanTargetRPM.map { String(format: "%.0f RPM", $0) } ?? "不可用")
                detailRow("实际转速 · F0Ac", value: model.snapshot.fanRPM.map { String(format: "%.0f RPM", $0) } ?? "不可用")
                detailRow("硬件最低 / 最高", value: "\(model.snapshot.fanMinRPM.map { String(Int($0)) } ?? "不可用") / \(model.snapshot.fanMaxRPM.map { String(Int($0)) } ?? "不可用") RPM")
            }
            Card(title: "软件内存与 CPU") {
                ProcessRows(snapshot: processes, limit: 10,
                            unavailableMessage: !model.monitoring ? "主窗口刷新已关闭" : model.snapshot.monitorPaused == true ? "采样已暂停，恢复后显示软件排行" : nil)
                Text("CPU 采用单核 100% 口径，多核进程可以超过 100%。按最外层应用包合并；共享页面会使合计与系统总量不同。").font(.caption2).foregroundStyle(.secondary)
            }
            if let interfaces = model.snapshot.interfaces {
                Card(title: "网络接口 · 64 位计数") {
                    Text("以下为启用的 en 接口；总速率为这些接口合计，不包含 VPN 虚拟接口或所有链路。切换接口后等待两次采样。").font(.caption).foregroundStyle(.secondary)
                    ForEach(interfaces) { item in
                        HStack {
                            Text(item.name).font(.callout.monospaced())
                            Spacer()
                            Label(Format.rate(item.upload), systemImage: "arrow.up").foregroundStyle(CareTheme.secondarySeries)
                            Label(Format.rate(item.download), systemImage: "arrow.down").foregroundStyle(CareTheme.accent)
                        }.font(.caption).monospacedDigit()
                        Text("本次接口累计：上传 \(Format.bytes(Int64(item.sent))) · 下载 \(Format.bytes(Int64(item.received)))").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
    private func summaryMetric(_ title: String, value: String, subtitle: String, symbol: String, fraction: Double) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 12)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 31, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6).accessibilityElement(children: .combine)
    }
    private func legend(_ title: String, color: Color) -> some View {
        HStack(spacing: 5) { Circle().fill(color).frame(width: 5, height: 5); Text(title).foregroundStyle(.secondary) }.font(.caption2)
    }
    private var chartLoading: some View { Text("正在收集趋势…").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 150) }
    private func detailRow(_ title: String, value: String) -> some View {
        HStack { Text(title).foregroundStyle(.secondary); Spacer(); Text(value).monospacedDigit() }.font(.callout)
    }
}
