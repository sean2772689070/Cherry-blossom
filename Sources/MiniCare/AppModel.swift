import MiniCareCore
import SwiftUI
import AppKit

@MainActor
final class AppModel: ObservableObject {
    let profile = MachineProfile.read()
    @Published var telemetryVisible = true
    @Published var snapshot = MachineSnapshot()
    @Published var history: [MetricPoint] = []
    @Published var monitoring = true
    @Published var connected = false
    @Published var attention: [String] = []
    private var pressureSince: Date?
    private var diskSince: Date?
    private var lastAttentionSample: Date?
    @Published var showHardwareDetails = CommandLine.arguments.contains("details")
    @Published var spaceResult: SpaceResult?
    @Published var scanProgress = ""
    @Published var scanning = false
    @Published var scanRoot: URL?
    @Published var message: String?
    private var scanProgressTask: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    private var monitorTask: Task<Void, Never>?
    private var sampling = false

    init(startMonitoring: Bool = true) {
        guard startMonitoring else { return }
        monitorTask = Task { [weak self] in
            await MonitorLifecycle.startMonitor()
            while !Task.isCancelled {
                // Do not retain the model across the sleep: its task must end
                // when the owning scene releases it.
                guard let interval = await self?.refreshIfVisible() else { return }
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            }
        }
    }

    deinit { monitorTask?.cancel(); scanProgressTask?.cancel(); scanTask?.cancel() }

    private func refreshIfVisible() async -> Double {
        if monitoring && telemetryVisible && NSApp.windows.contains(where: { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) }) { await refresh() }
        let interval = snapshot.sampleInterval ?? 2
        return interval.isFinite ? min(10, max(1, interval)) : 2
    }

    func refresh(forceVolumes: Bool = false) async {
        if forceVolumes {
            DistributedNotificationCenter.default().postNotificationName(Notification.Name("local.sean.MiniCare.refreshVolumes"), object: nil, userInfo: nil, deliverImmediately: true)
        }
        guard !sampling else { return }
        sampling = true
        defer { sampling = false }
        let value = await Task.detached(priority: .utility, operation: { MonitorIPC.fetch() }).value
        guard !Task.isCancelled else { return }
        guard let value else { if connected { connected = false }; return }
        let fresh = Date().timeIntervalSince(value.updated) < 15 && value.monitorPaused != true
        if connected != fresh { connected = fresh }
        if value.updated != snapshot.updated || value.monitorPaused != snapshot.monitorPaused || value.sampleInterval != snapshot.sampleInterval { snapshot = value }
        if value.monitorPaused != true, Date().timeIntervalSince(value.updated) < 15 {
            if let previous = lastAttentionSample, value.updated.timeIntervalSince(previous) > 10 { pressureSince = nil; diskSince = nil }
            lastAttentionSample = value.updated
            let pressure = value.memory?.pressure ?? 1
            let lowDisk = value.volumes.first(where: { !$0.external }).map { $0.free < 10_000_000_000 && $0.usedFraction > 0.9 } ?? false
            if pressure == 2 || pressure == 4 { pressureSince = pressureSince ?? value.updated } else { pressureSince = nil }
            if lowDisk { diskSince = diskSince ?? value.updated } else { diskSince = nil }
            var hints: [String] = []
            if let since = pressureSince, value.updated.timeIntervalSince(since) >= 60 { hints.append("系统报告内存压力已持续至少 1 分钟，可查看应用排行后按需退出闲置软件。") }
            if let since = diskSince, value.updated.timeIntervalSince(since) >= 60 { hints.append("内置盘可用空间低于 10 GB 且占用超过 90%，已持续至少 1 分钟，可先分析下载目录。") }
            if attention != hints { attention = hints }
        } else { if !attention.isEmpty { attention = [] }; pressureSince = nil; diskSince = nil }
        if fresh, value.cpuReady, history.last?.date != value.updated {
            history.append(MetricPoint(cpu: value.cpu, memory: value.memoryFraction * 100, gpu: value.gpu ?? 0, download: value.download, upload: value.upload, date: value.updated, networkReady: value.networkReady == true))
            if history.count > 60 { history.removeFirst(history.count - 60) }
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "分析这个文件夹"
        panel.directoryURL = LocalPaths.current.externalVolumeURL ?? FileServices.home
        if panel.runModal() == .OK, let url = panel.url { startScan(url) }
    }

    func startScan(_ url: URL) {
        guard !scanning else { return }
        scanRoot = url
        spaceResult = nil
        scanning = true
        let progress = ScanProgress()
        scanProgress = "准备分析…"
        scanProgressTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.scanProgress = progress.get()
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            }
        }
        scanTask = Task {
            let worker = Task.detached(priority: .utility) { FileServices.scan(url, progress: progress) }
            let result = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            scanProgressTask?.cancel(); scanProgressTask = nil
            spaceResult = result
            scanning = false
        }
    }

    func cancelScan() { scanTask?.cancel() }

}
