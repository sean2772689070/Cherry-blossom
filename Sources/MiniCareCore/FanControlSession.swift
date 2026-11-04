import Foundation

/// Owns restore/heartbeat state; serial hardware I/O never runs on the UI actor.
public actor FanControlSession {
    private var preferences: FanPreferences
    private var restorePending = true
    private var sleeping = false
    private var confirmAutomatic = false
    private var automaticConfirmed = false
    private var failures = 0
    private var session: String?
    private var policyID: String?
    private var ticks = 0
    private var runtime = FanRuntimeState.load()
    private let request: @Sendable (String) -> PrivilegedResult
    private let reloadPreferences: (@Sendable () -> FanPreferences)?
    private let persist: @Sendable (FanRuntimeState) -> Void
    private var latestStatus: FanStatus?
    private var roundTripMilliseconds: Double?
    public func observation() -> (FanStatus?, Double?) { (latestStatus, roundTripMilliseconds) }
    private func perform(_ command: String) -> PrivilegedResult {
        let start = ProcessInfo.processInfo.systemUptime
        let result = request(command)
        roundTripMilliseconds = (ProcessInfo.processInfo.systemUptime - start) * 1000
        if let status = FanStatus(result.raw) { latestStatus = status }
        else { latestStatus = nil }
        return result
    }

    public init(preferences: FanPreferences = .load(),
                reloadPreferences: (@Sendable () -> FanPreferences)? = nil,
                persist: @escaping @Sendable (FanRuntimeState) -> Void = { $0.save() },
                request: @escaping @Sendable (String) -> PrivilegedResult = {
                    HelperInstaller.installationSupported ? PrivilegedOperations.request($0, timeout: 12) : PrivilegedResult(ok: false, message: HelperInstaller.unavailableReason, raw: "")
                }) {
        self.preferences = preferences; self.request = request
        self.reloadPreferences = reloadPreferences; self.persist = persist
    }
    private func update(_ phase: String, _ detail: String, fallback: Bool = false) {
        let acknowledged = phase == "active" || phase == "automatic"
        guard runtime.phase != phase || runtime.detail != detail || acknowledged && runtime.appliedRevision != preferences.revision else { return }
        if acknowledged { runtime.appliedRevision = preferences.revision }
        runtime.phase = phase; runtime.detail = detail; runtime.changed = Date()
        if fallback { runtime.lastFallback = detail; runtime.fallbackDate = runtime.changed }
        persist(runtime)
    }
    public func settingsChanged(_ preferences: FanPreferences) {
        guard preferences != self.preferences else { return }
        confirmAutomatic = preferences.mode == "auto"; automaticConfirmed = false
        self.preferences = preferences; restorePending = true; failures = 0
        session = nil; policyID = nil
        update("pending", "准备恢复：\(preferences.title)")
    }
    public func suspend() {
        sleeping = true; automaticConfirmed = false
        restorePending = true; failures = 0
        if preferences.mode != "auto" {
            let result = perform("FAN AUTO")
            if !result.ok { update("fallback", "尚未确认系统接管：\(result.message)", fallback: true); return }
        }
        update("sleeping", "睡眠或退出期间由系统控制")
    }
    public func resume() { sleeping = false }
    public func tick() {
        guard !sleeping else { return }
        ticks += 1
        if ticks % 4 == 0, let value = reloadPreferences?(), value != preferences { settingsChanged(value) }
        guard preferences.mode != "auto" else {
            guard confirmAutomatic else { if !automaticConfirmed { update("idle", "没有自定义控制请求；实际模式以硬件读数为准") }; return }
            guard failures < 3 else { return }
            guard let status = FanStatus(perform("FAN STATUS").raw) else {
                update("waiting", "自动方案已保存，尚未连接助手确认"); return
            }
            if status.policy != 0 || status.mode != "auto" {
                let result = perform("FAN AUTO")
                guard result.ok else { failures += 1; update(failures >= 3 ? "failed" : "pending", "尚未确认系统接管：" + result.message); return }
            }
            guard let confirmed = FanStatus(perform("FAN STATUS").raw), confirmed.policy == 0, confirmed.mode == "auto" else {
                failures += 1; update("pending", "系统自动未通过硬件模式回读，等待再次确认"); return
            }
            confirmAutomatic = false; automaticConfirmed = true; restorePending = false; failures = 0
            update("automatic", "已通过硬件回读确认系统自动")
            return
        }
        if failures >= 3 {
            // A restarted helper gets a fresh session and explicitly reports
            // startup. Thermal fallback in the same session stays latched.
            if runtime.phase == "disconnected", let status = FanStatus(perform("FAN STATUS").raw),
               status.reason == "startup", status.session != session {
                failures = 0; restorePending = true
            } else { return }
        }
        if restorePending {
            let result = perform("FAN STATUS")
            guard let status = FanStatus(result.raw) else { update("waiting", result.message); return }
            guard status.version >= 9 else { update("upgrade", "请更新权限助手以启用 4200 RPM 限制和新温控算法"); return }
            guard status.policy >= 0 else { update("pending", "权限助手正在恢复系统自动，暂不应用手动方案"); return }
            guard status.supported else { failures = 3; update("unsupported", "当前机型尚未验证写入，仅提供只读监测"); return }
            let applied = perform(preferences.command)
            if applied.ok {
                guard let readback = FanStatus(perform("FAN STATUS").raw), readback.policy == (preferences.mode == "curve" ? 2 : 1) else {
                    failures = 3; update("fallback", "方案未通过硬件状态回读，请检查助手状态后重新应用", fallback: true); return
                }
                session = readback.session; policyID = readback.policyID
                restorePending = false; failures = 0
                update("active", "\(preferences.title)已生效 · 自定义上限 4200 RPM")
            } else {
                if !applied.raw.isEmpty { failures += 1 }
                update(failures >= 3 ? "failed" : "pending", applied.message)
            }
        } else {
            let result = perform("FAN LEASE")
            guard let status = FanStatus(result.raw) else {
                failures = 3; update("disconnected", "权限助手连接中断；停止续约并等待系统保护", fallback: true); return
            }
            if let session, status.session != session, status.reason == "startup" {
                self.session = nil; policyID = nil; restorePending = true
                update("pending", "权限助手已重启，准备恢复保存方案"); return
            }
            guard status.policy == (preferences.mode == "curve" ? 2 : 1), status.session == session, status.policyID == policyID else {
                failures = 3; update("fallback", status.reasonText, fallback: true); return
            }
        }
    }
}
