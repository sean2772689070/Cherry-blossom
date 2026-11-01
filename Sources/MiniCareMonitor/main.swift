import AppKit
import MiniCareCore
import CNativeSensors
import Darwin

@MainActor final class StatusView: NSView {
    static let brandWidth: CGFloat = 22
    var columns: [(StatusMetric, String, String)] = []
    var settings = MonitorSettings()
    private let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
    private let labelFont = NSFont.systemFont(ofSize: 7, weight: .medium)
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    static func width(_ metric: StatusMetric, first: Bool = false) -> CGFloat {
        if metric == .network { return first ? 74 : 78 }
        return first ? 30 : metric == .fan ? 40 : 37
    }

    func columnWidth(_ column: (StatusMetric, String, String), first: Bool) -> CGFloat {
        let font = column.0 == .network ? NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .medium) : valueFont
        let measured = max((column.1 as NSString).size(withAttributes: [.font: font]).width, (column.2 as NSString).size(withAttributes: [.font: column.0 == .network ? font : labelFont]).width)
        return max(settings.compact ? 26 : Self.width(column.0, first: first), ceil(measured) + (first ? 3 : settings.compact ? 6 : 10))
    }
    override func draw(_ dirtyRect: NSRect) {
        let color: NSColor = .white
        let valueAttributes: [NSAttributedString.Key: Any] = [.font: valueFont, .foregroundColor: color]
        let labelAttributes: [NSAttributedString.Key: Any] = [.font: labelFont, .foregroundColor: NSColor.white]
        var x: CGFloat = 0
        for (index, column) in columns.enumerated() {
            let width = columnWidth(column, first: index == 0)
            if column.0 == .network {
                let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .medium), .foregroundColor: color]
                let leading: CGFloat = index == 0 ? 1 : 5
                (column.1 as NSString).draw(at: NSPoint(x: x + leading, y: max(0, (bounds.height - 21) / 2)), withAttributes: attributes)
                (column.2 as NSString).draw(at: NSPoint(x: x + leading, y: max(10, (bounds.height - 21) / 2 + 10)), withAttributes: attributes)
            } else {
                let text = column.1 as NSString
                let textWidth = text.size(withAttributes: valueAttributes).width
                let y = settings.showLabels && !settings.compact ? max(0, (bounds.height - 22) / 2) : (bounds.height - 12) / 2
                let leading = index == 0 ? CGFloat(1) : (width - textWidth) / 2
                text.draw(at: NSPoint(x: x + leading, y: y), withAttributes: valueAttributes)
                if settings.showLabels && !settings.compact {
                    let label = column.2 as NSString
                    let labelWidth = label.size(withAttributes: labelAttributes).width
                    let labelX = index == 0 ? max(1, leading + (textWidth - labelWidth) / 2) : (width - labelWidth) / 2
                    label.draw(at: NSPoint(x: x + labelX, y: y + 11), withAttributes: labelAttributes)
                }
            }
            x += width
            if settings.separators && index < columns.count - 1 {
                NSColor.white.withAlphaComponent(0.65).setStroke()
                let path = NSBezierPath()
                path.move(to: NSPoint(x: x, y: 4)); path.line(to: NSPoint(x: x, y: bounds.height - 4))
                path.lineWidth = 0.5; path.stroke()
            }
        }
        // A tiny vector blossom keeps bitmap decoding out of the monitor.
        let center = NSPoint(x: x + 12, y: bounds.midY)
        NSColor.white.setFill()
        for index in 0..<5 {
            NSGraphicsContext.saveGraphicsState()
            let translation = AffineTransform(translationByX: center.x, byY: center.y)
            (translation as NSAffineTransform).concat()
            let rotation = AffineTransform(rotationByDegrees: CGFloat(index) * 72)
            (rotation as NSAffineTransform).concat()
            let petal = NSBezierPath()
            petal.move(to: NSPoint(x: 0, y: 0))
            petal.curve(to: NSPoint(x: -1.5, y: 7), controlPoint1: NSPoint(x: -4, y: 2), controlPoint2: NSPoint(x: -4, y: 5.5))
            petal.line(to: NSPoint(x: 0, y: 5.8)); petal.line(to: NSPoint(x: 1.5, y: 7))
            petal.curve(to: NSPoint(x: 0, y: 0), controlPoint1: NSPoint(x: 4, y: 5.5), controlPoint2: NSPoint(x: 4, y: 2))
            petal.close(); petal.fill()
            NSGraphicsContext.restoreGraphicsState()
        }

    }
}

@MainActor final class MonitorDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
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
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(quitAll), name: MonitorSettings.quitNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(refreshVolumes), name: Notification.Name("local.sean.MiniCare.refreshVolumes"), object: nil)
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        center.addObserver(self, selector: #selector(topologyChanged), name: NSWorkspace.didMountNotification, object: nil)
        center.addObserver(self, selector: #selector(topologyChanged), name: NSWorkspace.didUnmountNotification, object: nil)
        scheduleTimer()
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
        guard settings["windowsEnabled"] as? Bool == true || settings["launcherEnabled"] as? Bool == true || settings["clipboardEnabled"] as? Bool == true || mouse?["enabled"] as? Bool == true else { return }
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
            var snapshot = await sensors.snapshot(forceVolumes: force)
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
        func width() -> CGFloat { columns.enumerated().reduce(StatusView.brandWidth + 1) { $0 + statusView.columnWidth($1.element, first: $1.offset == 0) } }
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
        add("监控进程物理内存 \(Format.bytes(Int64(mc_physical_footprint())))", nil)
        menu.addItem(.separator())
        add("打开主面板", #selector(openDashboard))
        add("自定义状态栏…", #selector(openSettings))
        add(paused ? "恢复指标采样" : "暂停指标采样（风扇继续）", #selector(togglePause))
        menu.addItem(.separator())
        add("彻底退出 Cherry blossom（停止工具与任务）", #selector(requestQuitAll))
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
        Task {
            await fanSession.suspend()
            for application in NSWorkspace.shared.runningApplications where ["local.sean.MiniCare", "local.sean.MiniCare.panel"].contains(application.bundleIdentifier ?? "") { application.terminate() }
            NSApplication.shared.terminate(nil)
        }
    }

    @objc private func statusClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
            return
        }
        if let panel = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "local.sean.MiniCare.panel" }) { panel.terminate(); return }
        let mainApp = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let panel = mainApp.appendingPathComponent("Contents/Library/MiniCarePanel.app")
        let frame = statusItem.button?.window?.frame ?? .zero
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = ["--anchor-x", "\(frame.midX)", "--anchor-y", "\(frame.minY)"]
        NSWorkspace.shared.openApplication(at: panel, configuration: configuration)
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.cancel(); fanTimer?.cancel(); server?.stop()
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
