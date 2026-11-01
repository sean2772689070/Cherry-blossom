import AppKit
import ApplicationServices
import CherryToolsCore

final class MouseTools: @unchecked Sendable {
    private let lifecycle = NSLock()
    private var eventLoop: CFRunLoop?
    private var worker: Thread?
    private var ended: DispatchSemaphore?
    private var available = false
    private var stopRequested = false
    private final class ActiveResult: @unchecked Sendable { let lock = NSLock(); var value = false }
    var active: Bool {
        let result = ActiveResult(), ready = DispatchSemaphore(value: 0)
        onEventLoop { [self] in
            let value = tap.map { CFMachPortIsValid($0) && CGEvent.tapIsEnabled(tap: $0) } ?? false
            result.lock.withLock { result.value = value }; ready.signal()
        }
        guard ready.wait(timeout: .now() + 0.25) == .success else { return false }
        return result.lock.withLock { result.value }
    }
    private var tap: CFMachPort?
    var hasDedicatedEventLoop: Bool { lifecycle.withLock { eventLoop != nil && worker != nil } }
    private var source: CFRunLoopSource?
    private var timer: Timer?
    private var reservoir = ScrollAccumulator()
    private var lastTick = ProcessInfo.processInfo.systemUptime
    private var settings = MouseToolsSettings()
    private let marker: Int64 = 0x434845525259
    private var excluded = false
    private var workspaceObserver: NSObjectProtocol?
    private var scrollFlags: CGEventFlags = []
    @MainActor func start(_ value: MouseToolsSettings) throws {
        stop()
        guard value.enabled else { return }
        guard AXIsProcessTrusted() else { throw FinderToolError("鼠标工具需要辅助功能权限；未接管任何鼠标事件。") }
        let ready = DispatchSemaphore(value: 0), completed = DispatchSemaphore(value: 0)
        lifecycle.lock()
        guard worker == nil else { lifecycle.unlock(); throw FinderToolError("鼠标事件线程正在停止，请稍后重试。") }
        ended = completed; stopRequested = false
        let initialExcluded = NSWorkspace.shared.frontmostApplication?.bundleIdentifier.map { value.excludedBundleIDs.contains($0) } ?? false
        let thread = Thread { [self] in
            settings = value; excluded = initialExcluded
            let loop = CFRunLoopGetCurrent()!
            lifecycle.withLock { eventLoop = loop }
            let mask = CGEventMask(1 << CGEventType.scrollWheel.rawValue)
            tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, pointer in
                guard let pointer else { return Unmanaged.passUnretained(event) }
                return Unmanaged<MouseTools>.fromOpaque(pointer).takeUnretainedValue().handle(type, event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque())
            if let tap {
                source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
                CFRunLoopAddSource(loop, source, .commonModes); CGEvent.tapEnable(tap: tap, enable: true)
                lifecycle.withLock { available = true }
            }
            ready.signal()
            if tap != nil && !lifecycle.withLock({ stopRequested }) { CFRunLoopRun() }
            timer?.invalidate(); timer = nil; reservoir.reset()
            if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
            if let source { CFRunLoopRemoveSource(loop, source, .commonModes) }
            tap = nil; source = nil
            lifecycle.withLock { available = false; eventLoop = nil; worker = nil }
            completed.signal()
        }
        thread.name = "Cherry blossom mouse events"; thread.qualityOfService = .userInteractive
        worker = thread; lifecycle.unlock(); thread.start()
        guard ready.wait(timeout: .now() + 2) == .success, active else {
            stop(); throw FinderToolError("系统未允许鼠标事件接管，请检查辅助功能权限。")
        }
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let excluded = NSWorkspace.shared.frontmostApplication?.bundleIdentifier.map { value.excludedBundleIDs.contains($0) } ?? false
                self.onEventLoop { self.excluded = excluded; self.reservoir.reset(); self.timer?.invalidate(); self.timer = nil }
            }
        }
    }
    private func onEventLoop(_ action: @escaping @Sendable () -> Void) {
        lifecycle.lock(); let loop = eventLoop; lifecycle.unlock()
        if let loop { CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue, action); CFRunLoopWakeUp(loop) }
    }
    @MainActor func stop() {
        if let workspaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver) }; workspaceObserver = nil
        lifecycle.lock(); stopRequested = true; let loop = eventLoop, completed = ended; lifecycle.unlock()
        if let loop { CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { CFRunLoopStop(loop) }; CFRunLoopWakeUp(loop); _ = completed?.wait(timeout: .now() + 2) }
    }
    private func keyHeld(_ key: Int64, event: CGEvent) -> Bool {
        switch key {
        case 55, 54: event.flags.contains(.maskCommand)
        case 56, 60: event.flags.contains(.maskShift)
        case 58, 61: event.flags.contains(.maskAlternate)
        case 59, 62: event.flags.contains(.maskControl)
        default: false
        }
    }
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            reservoir.reset(); timer?.invalidate(); timer = nil
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard type == .scrollWheel, event.getIntegerValueField(.eventSourceUserData) != marker else { return Unmanaged.passUnretained(event) }
        if event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 || excluded || keyHeld(settings.blockKey, event: event) {
            reservoir.reset(); timer?.invalidate(); timer = nil
            return Unmanaged.passUnretained(event)
        }
        scrollFlags = event.flags
        let rawX = event.getDoubleValueField(.scrollWheelEventDeltaAxis2), rawY = event.getDoubleValueField(.scrollWheelEventDeltaAxis1)
        let x = rawX * (settings.reverseHorizontal ? -1 : 1), y = rawY * (settings.reverseVertical ? -1 : 1)
        let temporarilyPlain = keyHeld(settings.toggleKey, event: event)
        if temporarilyPlain { reservoir.reset(); timer?.invalidate(); timer = nil }
        let smoothX = settings.smoothHorizontal && !temporarilyPlain, smoothY = settings.smoothVertical && !temporarilyPlain
        if !smoothX && !smoothY {
            if let copy = event.copy() {
                for field in [CGEventField.scrollWheelEventDeltaAxis1, .scrollWheelEventPointDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis1] { copy.setDoubleValueField(field, value: event.getDoubleValueField(field) * (settings.reverseVertical ? -1 : 1)) }
                for field in [CGEventField.scrollWheelEventDeltaAxis2, .scrollWheelEventPointDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis2] { copy.setDoubleValueField(field, value: event.getDoubleValueField(field) * (settings.reverseHorizontal ? -1 : 1)) }
                return Unmanaged.passRetained(copy)
            }
            return Unmanaged.passUnretained(event)
        }
        let acceleration = keyHeld(settings.dashKey, event: event) ? 2.5 : 1
        let scale = settings.step * max(0.1, settings.speed) / 3 * acceleration
        if !smoothX || !smoothY {
            let plainX = smoothX ? 0 : x * settings.step / 3, plainY = smoothY ? 0 : y * settings.step / 3
            if plainX != 0 || plainY != 0,
               let plain = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(plainY), wheel2: Int32(plainX), wheel3: 0) {
                plain.flags = event.flags; plain.setIntegerValueField(.eventSourceUserData, value: marker); plain.post(tap: .cgSessionEventTap)
            }
        }
        reservoir.add(x: smoothX ? (abs(rawX) >= settings.deadZone ? x * scale : x * settings.step / 3) : 0,
                      y: smoothY ? (abs(rawY) >= settings.deadZone ? y * scale : y * settings.step / 3) : 0)
        if timer == nil {
            lastTick = ProcessInfo.processInfo.systemUptime
            let timer = Timer(timeInterval: 1 / 120, repeats: true) { [weak self] _ in self?.tick() }
            self.timer = timer; RunLoop.current.add(timer, forMode: .common)
        }
        return nil
    }
    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let value = reservoir.tick(elapsed: now - lastTick, duration: settings.duration / 30)
        lastTick = now
        if value.0 != 0 || value.1 != 0,
           let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: value.1, wheel2: value.0, wheel3: 0) {
            event.setIntegerValueField(.eventSourceUserData, value: marker)
            event.flags = scrollFlags
            event.post(tap: .cgSessionEventTap)
        }
        if !value.2 { timer?.invalidate(); timer = nil }
    }
}
