import AppKit
import MiniCareCore
import CNativeSensors
import Darwin
import UserNotifications

@MainActor final class StatusView: NSView {
    var columns: [(StatusMetric, String, String)] = []
    var settings = MonitorSettings()
    private let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
    private let labelFont = NSFont.systemFont(ofSize: 7, weight: .medium)
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    static func width(_ metric: StatusMetric, first: Bool = false) -> CGFloat {
        if metric == .network { return 62 }
        return metric == .fan ? 32 : 28
    }

    func columnWidth(_ column: (StatusMetric, String, String), first: Bool) -> CGFloat {
        let font = column.0 == .network ? NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .medium) : valueFont
        let measured = max((column.1 as NSString).size(withAttributes: [.font: font]).width, (column.2 as NSString).size(withAttributes: [.font: column.0 == .network ? font : labelFont]).width)
        return max(settings.compact ? 24 : Self.width(column.0, first: first), ceil(measured) + (settings.compact ? 4 : 6))
    }
    override func draw(_ dirtyRect: NSRect) {
        let color: NSColor = .labelColor
        let valueAttributes: [NSAttributedString.Key: Any] = [.font: valueFont, .foregroundColor: color]
        let labelAttributes: [NSAttributedString.Key: Any] = [.font: labelFont, .foregroundColor: color]
        var x: CGFloat = 0
        for (index, column) in columns.enumerated() {
            let width = columnWidth(column, first: index == 0)
            if column.0 == .network {
                let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .medium), .foregroundColor: color]
                let leading: CGFloat = 3
                (column.1 as NSString).draw(at: NSPoint(x: x + leading, y: max(0, (bounds.height - 21) / 2)), withAttributes: attributes)
                (column.2 as NSString).draw(at: NSPoint(x: x + leading, y: max(10, (bounds.height - 21) / 2 + 10)), withAttributes: attributes)
            } else {
                let text = column.1 as NSString
                let textWidth = text.size(withAttributes: valueAttributes).width
                let y = settings.showLabels && !settings.compact ? max(0, (bounds.height - 22) / 2) : (bounds.height - 12) / 2
                let leading = (width - textWidth) / 2
                text.draw(at: NSPoint(x: x + leading, y: y), withAttributes: valueAttributes)
                if settings.showLabels && !settings.compact {
                    let label = column.2 as NSString
                    let labelWidth = label.size(withAttributes: labelAttributes).width
                    let labelX = (width - labelWidth) / 2
                    label.draw(at: NSPoint(x: x + labelX, y: y + 11), withAttributes: labelAttributes)
                }
            }
            x += width
            if settings.separators && index < columns.count - 1 {
                color.withAlphaComponent(0.35).setStroke()
                let path = NSBezierPath()
                path.move(to: NSPoint(x: x, y: 4)); path.line(to: NSPoint(x: x, y: bounds.height - 4))
                path.lineWidth = 0.5; path.stroke()
            }
        }

    }
}

@MainActor final class MonitorDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private var statusItem: NSStatusItem!
    private var statusView: StatusView!
    private var timer: DispatchSourceTimer?
    private let sensors = Sensors()
    private var settings = MonitorSettings.load()
    private var latest = MachineSnapshot()
    private var server: SnapshotServer?
    private var sampling = false
    private var forceTopology = false
    private var sleeping = false
    private var paused = false
    private var menu: NSMenu!
    private var lastRender = ""
    private var hiddenMetrics = 0
    private var lockFD: Int32 = -1
    private let fanSession = FanControlSession(reloadPreferences: { FanPreferences.load() })
    private var fanTimer: DispatchSourceTimer?
    private var fanTickRunning = false
    private var quitting = false
    private var settingsRefreshTicks = 0
    private var fanObservation: (FanStatus?, Double?) = (nil, nil)
    private var developmentTimer: DispatchSourceTimer?
    private var developmentCheck: Process?
    private var lastDevelopmentAttempt = Date.distantPast
    private var developmentDefaults: UserDefaults { UserDefaults(suiteName: "local.sean.MiniCare.development")! }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let directory = URL(fileURLWithPath: MonitorIPC.socketPath).deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
            guard (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(), attributes[.type] as? FileAttributeType == .typeDirectory else { NSApplication.shared.terminate(nil); return }
            chmod(directory.path, 0o700)
        } catch { NSApplication.shared.terminate(nil); return }
        lockFD = open(directory.appendingPathComponent("instance.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { NSApplication.shared.terminate(nil); return }
        server = SnapshotServer()
        UNUserNotificationCenter.current().delegate = self
        startCompanionIfNeeded()
        statusItem = NSStatusBar.system.statusItem(withLength: 100)
        statusView = StatusView(frame: .zero)
        if let button = statusItem.button { statusView.frame = button.bounds; statusView.autoresizingMask = [.width, .height]; button.addSubview(statusView) }
        menu = NSMenu(); menu.delegate = self
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(settingsChanged), name: MonitorSettings.changedNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(fanSettingsChanged), name: FanPreferences.changed, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(togglePause), name: Notification.Name("local.sean.MiniCare.togglePause"), object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(showQuickPanel), name: Notification.Name("local.sean.MiniCare.showQuickPanel"), object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(quitAll), name: MonitorSettings.quitNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(refreshVolumes), name: Notification.Name("local.sean.MiniCare.refreshVolumes"), object: nil)
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        center.addObserver(self, selector: #selector(topologyChanged), name: NSWorkspace.didMountNotification, object: nil)
        center.addObserver(self, selector: #selector(topologyChanged), name: NSWorkspace.didUnmountNotification, object: nil)
        scheduleTimer()
        let developmentSource = DispatchSource.makeTimerSource(queue: .main)
        developmentSource.schedule(deadline: .now() + 15, repeating: 3600, leeway: .seconds(60))
        developmentSource.setEventHandler { [weak self] in self?.checkDevelopmentUpdates() }
        developmentSource.resume(); developmentTimer = developmentSource
        let fanSource = DispatchSource.makeTimerSource(queue: .main)
        fanSource.schedule(deadline: .now(), repeating: 4, leeway: .milliseconds(150))
        fanSource.setEventHandler { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.settingsRefreshTicks += 1
                if self.settingsRefreshTicks % 4 == 0, MonitorSettings.load() != self.settings { self.settingsChanged() }
                guard !self.fanTickRunning, !self.quitting else { return }
                self.fanTickRunning = true
                await self.fanSession.tick()
                self.fanObservation = await self.fanSession.observation()
                self.fanTickRunning = false
            }
        }
        fanSource.resume(); fanTimer = fanSource
        render()
    }

    private func scheduleTimer() {
        timer?.cancel()
        guard !sleeping && !paused else { return }
        let source = DispatchSource.makeTimerSource(queue: .main)
        let seconds = min(10, max(1, settings.interval))
        source.schedule(deadline: .now(), repeating: seconds, leeway: .milliseconds(150))
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.sample() } }
        source.resume(); timer = source
    }

    private func startCompanionIfNeeded() {
        let settingsURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MiniCare/Tools/companion.json")
        guard let info = try? settingsURL.resourceValues(forKeys: [.fileSizeKey]), (info.fileSize ?? 0) < 65536,
              let data = try? Data(contentsOf: settingsURL), let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let mouse = settings["mouse"] as? [String: Any]
        guard mouse?["enabled"] as? Bool == true else { return }
        let contents = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let agent = contents.appendingPathComponent("Library/CherryAgent.app")
        let configuration = NSWorkspace.OpenConfiguration(); configuration.activates = false
        NSWorkspace.shared.openApplication(at: agent, configuration: configuration)
    }

    private func sample() {
        guard !sampling else { return }
        sampling = true
        let force = forceTopology; forceTopology = false
        Task {
            var snapshot = await sensors.snapshot(forceVolumes: force, includeCoreDetails: server?.hasRecentClient == true)
            snapshot.monitorPaused = self.paused
            snapshot.sampleInterval = self.settings.interval
            snapshot.fanControlStatus = fanObservation.0
            snapshot.helperRoundTripMilliseconds = fanObservation.1
            let data = try? JSONEncoder().encode(snapshot)
            await MainActor.run {
                self.latest = snapshot
                if let data { self.server?.update(data) }
                self.render(); self.sampling = false
                if snapshot.cpuReady, let index = CommandLine.arguments.firstIndex(of: "--render-status"), CommandLine.arguments.indices.contains(index + 1) {
                    let url = URL(fileURLWithPath: CommandLine.arguments[index + 1])
                    if let bitmap = self.statusView.bitmapImageRepForCachingDisplay(in: self.statusView.bounds) {
                        self.statusView.cacheDisplay(in: self.statusView.bounds, to: bitmap)
                        if let png = bitmap.representation(using: .png, properties: [:]) { try? png.write(to: url) }
                    }
                    NSApplication.shared.terminate(nil)
                }
            }
        }
    }

    private func render() {
        let metrics = settings.order.filter { settings.enabled.contains($0) }
        let selected = metrics.isEmpty ? [StatusMetric.cpu] : metrics
        var columns = selected.map { metric -> (StatusMetric, String, String) in
            let value: String
            switch metric {
            case .cpu: value = latest.cpuReady ? "\(Int(latest.cpu.rounded()))%" : "—"
            case .gpu: value = latest.gpu.map { "\(Int($0.rounded()))%" } ?? "—"
            case .memory: value = latest.memory?.valid == true ? "\(Int((latest.memoryFraction * 100).rounded()))%" : "—"
            case .disk: value = latest.volumes.first(where: { $0.path == settings.diskPath }).map { "\(Int(($0.usedFraction * 100).rounded()))%" } ?? "—"
            case .temperature: value = latest.temperature.map { "\(Int($0.rounded()))°C" } ?? "—"
            case .fan: value = latest.fanRPM.map { "\(Int($0.rounded()))" } ?? "—"
            case .network: return (metric, latest.networkReady == false ? "↑ —" : "↑ " + Self.speed(latest.upload), latest.networkReady == false ? "↓ —" : "↓ " + Self.speed(latest.download))
            }
            return (metric, value, metric.label)
        }
        statusView.settings = settings
        let screenWidth = statusItem.button?.window?.screen?.visibleFrame.width ?? NSScreen.main?.visibleFrame.width ?? 1440
        let budget = min(settings.maximumWidth, screenWidth * 0.35)
        func width() -> CGFloat { columns.enumerated().reduce(CGFloat(1)) { $0 + statusView.columnWidth($1.element, first: $1.offset == 0) } }
        while columns.count > 1 && width() > budget { columns.removeLast() }
        hiddenMetrics = selected.count - columns.count
        let signature = columns.map { $0.0.rawValue + $0.1 + $0.2 }.joined() + "\(settings.showLabels)\(settings.separators)\(settings.compact)\(settings.maximumWidth)"
        guard signature != lastRender else { return }
        lastRender = signature
        statusItem.length = width()
        if let button = statusItem.button { statusView.frame = button.bounds }
        statusView.settings = settings; statusView.columns = columns; statusView.needsDisplay = true
        statusItem.button?.toolTip = paused ? "Cherry blossom · 监控暂停" : "Cherry blossom · 点击查看快速面板 · 右键显示菜单" + (hiddenMetrics > 0 ? " · 另有 \(hiddenMetrics) 项因宽度隐藏，可调整优先顺序" : "")
        statusItem.button?.setAccessibilityLabel("Cherry blossom " + columns.map { $0.0.name + " " + $0.1 }.joined(separator: "，"))
    }

    static func speed(_ bytes: Double) -> String {
        let bytes = max(0, bytes)
        if bytes >= 1_000_000_000 { return String(format: "%.1f GB/s", bytes / 1_000_000_000) }
        if bytes >= 1_000_000 { return String(format: "%.1f MB/s", bytes / 1_000_000) }
        if bytes >= 1000 { return String(format: "%.1f KB/s", bytes / 1000) }
        return "\(Int(bytes)) B/s"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        add("Cherry blossom · 轻量监控", nil)
        if hiddenMetrics > 0 { add("宽度限制隐藏了 \(hiddenMetrics) 项，设置中的顺序决定优先级", nil) }
        add("CPU \(latest.cpuReady ? "\(Int(latest.cpu))%" : "不可用") · GPU \(latest.gpu.map { "\(Int($0))%" } ?? "不可用")", nil)
        add("内存 \(Format.bytes(Int64(latest.memoryUsed))) · 交换 \(Format.bytes(Int64(latest.swapUsed)))", nil)
        add("CPU 温度 \(latest.temperature.map { String(format: "%.1f°C", $0) } ?? "不可用") · 风扇 \(latest.fanRPM.map { "\(Int($0)) RPM" } ?? "不可用")", nil)
        menu.addItem(.separator())
        add("快速面板", #selector(showQuickPanel))
        add("打开主窗口", #selector(openDashboard))
        let updateCount = developmentDefaults.integer(forKey: "updateCount")
        add(updateCount > 0 ? "开发环境：\(updateCount) 项版本更新…" : "开发环境与版本更新…", #selector(openDevelopment))
        add("自定义状态栏…", #selector(openSettings))
        add(paused ? "恢复指标采样" : "暂停指标采样（风扇继续）", #selector(togglePause))
        menu.addItem(.separator())
        add("复制本机状态", #selector(copySummary))
        add("打开下载文件夹", #selector(openDownloads))
        add("压缩与解压…", #selector(openArchives))
        menu.addItem(.separator())
        add("彻底退出 Cherry blossom（停止工具与任务）", #selector(requestQuitAll))
    }

    @objc private func copySummary() {
        let text = "CPU \(latest.cpuReady ? "\(Int(latest.cpu))%" : "—") · 内存 \(Format.bytes(Int64(latest.memoryUsed))) · 温度 \(latest.temperature.map { String(format: "%.0f°C", $0) } ?? "—")"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    @objc private func openDownloads() {
        NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads"))
    }
    @objc private func openArchives() {
        if let url = URL(string: "cherry-tools://tool/archives") { NSWorkspace.shared.open(url) }
    }

    private func add(_ title: String, _ action: Selector?) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self; item.isEnabled = action != nil; menu.addItem(item)
    }

    @objc private func settingsChanged() { settings = MonitorSettings.load(); lastRender = ""; render(); scheduleTimer() }
    @objc private func willSleep() {
        sleeping = true; timer?.cancel(); timer = nil
        Task { await fanSession.suspend() }
    }
    @objc private func didWake() {
        sleeping = false
        Task {
            await fanSession.resume()
            await fanSession.tick()
            await sensors.resetRates()
            scheduleTimer()
        }
    }
    @objc private func refreshVolumes() { Task { await sensors.refreshVolumes() } }
    @objc private func topologyChanged() { forceTopology = true; sample() }
    @objc private func togglePause() {
        paused.toggle(); latest.monitorPaused = paused
        if let data = try? JSONEncoder().encode(latest) { server?.update(data) }
        timer?.cancel(); timer = nil
        Task { if !paused { await sensors.resetRates() }; scheduleTimer() }
        statusItem.button?.toolTip = paused ? "Cherry blossom · 监控暂停" : "Cherry blossom"
    }
    @objc private func openDashboard() { openMain(settings: false) }
    @objc private func openSettings() { openMain(settings: true) }
    @objc private func openDevelopment() {
        let mainApp = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        DistributedNotificationCenter.default().postNotificationName(Notification.Name("local.sean.MiniCare.showPage"), object: "development", userInfo: nil, deliverImmediately: true)
        let configuration = NSWorkspace.OpenConfiguration(); configuration.arguments = ["--page", "development"]
        NSWorkspace.shared.openApplication(at: mainApp, configuration: configuration)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let development = response.notification.request.identifier == "development-updates"
        if development { await MainActor.run { self.openDevelopment() } }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    private func checkDevelopmentUpdates() {
        guard !quitting, developmentCheck == nil, (developmentDefaults.object(forKey: "automatic") as? Bool ?? true),
              Date().timeIntervalSince(lastDevelopmentAttempt) > 3500 else { return }
        let nextCheck = developmentDefaults.double(forKey: "nextCheck")
        guard Date().timeIntervalSince1970 >= nextCheck else { notifyDevelopmentUpdates(); return }
        let mainApp = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let executable = mainApp.appendingPathComponent("Contents/Library/DevelopmentUpdateCheck")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { return }
        lastDevelopmentAttempt = Date()
        let process = Process(); process.executableURL = executable
        process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] process in
            let succeeded = process.terminationStatus == 0
            Task { @MainActor in
                self?.developmentCheck = nil
                if succeeded { self?.notifyDevelopmentUpdates() }
            }
        }
        do {
            try process.run(); developmentCheck = process
            DispatchQueue.main.asyncAfter(deadline: .now() + 240) { [weak self] in
                if self?.developmentCheck === process, process.isRunning { process.terminate() }
            }
        } catch { developmentCheck = nil }
    }

    private func notifyDevelopmentUpdates() {
        let fingerprints = developmentDefaults.stringArray(forKey: "fingerprints") ?? []
        let notified = Set(developmentDefaults.stringArray(forKey: "notified") ?? [])
        let fresh = Set(fingerprints).subtracting(notified)
        guard !fresh.isEmpty else { return }
        let titles = developmentDefaults.stringArray(forKey: "updateTitles") ?? []
        let center = UNUserNotificationCenter.current()
        Task {
            do {
                let settings = await center.notificationSettings()
                var authorized = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
                if settings.authorizationStatus == .notDetermined { authorized = try await center.requestAuthorization(options: [.alert, .sound]) }
                guard authorized else { return }
                let content = UNMutableNotificationContent()
                content.title = "开发环境有 \(fingerprints.count) 项版本更新"
                content.body = titles.prefix(3).joined(separator: "\n") + "\n右键菜单栏，打开开发环境查看。"
                content.sound = .default
                try await center.add(UNNotificationRequest(identifier: "development-updates", content: content, trigger: nil))
                developmentDefaults.set(Array(notified.union(fresh)).suffix(300).map { $0 }, forKey: "notified")
            } catch { /* The menu remains available when system notifications cannot be delivered. */ }
        }
    }
    private func openMain(settings: Bool) {
        let mainApp = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        if settings {
            DistributedNotificationCenter.default().postNotificationName(Notification.Name("local.sean.MiniCare.showSettings"), object: nil, userInfo: nil, deliverImmediately: true)
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = settings ? ["--settings"] : []
        NSWorkspace.shared.openApplication(at: mainApp, configuration: configuration)
    }
    @objc private func requestQuitAll() {
        DistributedNotificationCenter.default().postNotificationName(MonitorSettings.quitNotification, object: nil, userInfo: nil, deliverImmediately: true)
    }
    @objc private func quitAll() {
        guard !quitting else { return }
        quitting = true
        fanTimer?.cancel()
        developmentTimer?.cancel(); developmentCheck?.terminate()
        Task {
            await fanSession.suspend()
            for application in NSWorkspace.shared.runningApplications where ["local.sean.MiniCare", "local.sean.MiniCare.panel"].contains(application.bundleIdentifier ?? "") { application.terminate() }
            NSApplication.shared.terminate(nil)
        }
    }

    @objc private func statusClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp || NSApp.currentEvent?.modifierFlags.contains(.control) == true {
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
            return
        }
        if let panel = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "local.sean.MiniCare.panel" }) { panel.terminate(); return }
        showQuickPanel()
    }

    @objc private func showQuickPanel() {
        let mainApp = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let panel = mainApp.appendingPathComponent("Contents/Library/MiniCarePanel.app")
        let frame = statusItem.button?.window?.frame ?? .zero
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = ["--anchor-x", "\(frame.midX)", "--anchor-y", "\(frame.minY)"]
        NSWorkspace.shared.openApplication(at: panel, configuration: configuration)
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.cancel(); fanTimer?.cancel(); developmentTimer?.cancel(); developmentCheck?.terminate(); server?.stop()
        if lockFD >= 0 { close(lockFD) }
    }
    @objc private func fanSettingsChanged() {
        Task {
            await fanSession.settingsChanged(FanPreferences.load())
            await fanSession.tick()
        }
    }
}

let application = NSApplication.shared
let delegate = MonitorDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
