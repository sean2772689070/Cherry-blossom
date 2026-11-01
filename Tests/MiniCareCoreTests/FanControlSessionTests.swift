import Foundation
import Testing
import CNativeSensors
@testable import MiniCareCore

private final class HelperStub: @unchecked Sendable {
    private let lock = NSLock()
    private var commands: [String] = []
    private var policy = 0
    private var offline = 0
    private var rejection = false
    private var reason = "startup"
    private var session = "one"
    private var version = 9
    init(offline: Int = 0, rejection: Bool = false) { self.offline = offline; self.rejection = rejection }
    func request(_ command: String) -> PrivilegedResult {
        lock.lock(); defer { lock.unlock() }
        commands.append(command)
        var raw = ""
        if offline > 0 { offline -= 1 }
        else if command.hasPrefix("FAN CURVE") || command.hasPrefix("FAN RPM") {
            if rejection { raw = "ERR sensor unavailable" }
            else { policy = command.hasPrefix("FAN CURVE") ? 2 : 1; reason = "applied"; raw = "OK applied" }
        } else if command == "FAN AUTO" { policy = 0; reason = "requested_auto"; raw = "OK automatic" }
        else { raw = "OK version=\(version) policy=\(policy) mode=\(policy == 0 ? "auto" : "manual") session=\(session) policy_id=1 reason=\(reason) supported=1 cap=4200" }
        return PrivilegedResult(ok: raw.hasPrefix("OK"), message: raw, raw: raw)
    }
    func fallback(_ value: String) { lock.lock(); defer { lock.unlock() }; policy = 0; reason = value }
    func restart() { lock.lock(); defer { lock.unlock() }; policy = 0; reason = "startup"; session = "two" }
    func disconnect() { lock.lock(); defer { lock.unlock() }; offline = 1 }
    func oldVersion() { lock.lock(); defer { lock.unlock() }; version = 7 }
    var recorded: [String] { lock.lock(); defer { lock.unlock() }; return commands }
}
private func curve() -> FanPreferences { var result = FanPreferences(); result.mode = "curve"; return result }
private func session(_ helper: HelperStub, preferences: FanPreferences = curve()) -> FanControlSession {
    FanControlSession(preferences: preferences, persist: { _ in }, request: helper.request)
}
@Test func retriesRestorationUntilHelperIsReady() async {
    let helper = HelperStub(offline: 2)
    let control = session(helper)
    for _ in 0..<4 { await control.tick() }
    #expect(helper.recorded.filter { $0.hasPrefix("FAN CURVE") }.count == 1)
    #expect(helper.recorded.last == "FAN LEASE")
}
@Test func wakeRestoresSavedPolicyAndSleepStopsHeartbeat() async {
    let helper = HelperStub(), preferences = curve()
    let control = session(helper)
    await control.tick(); await control.suspend()
    let count = helper.recorded.count
    await control.tick()
    #expect(helper.recorded.count == count)
    await control.resume(); await control.tick()
    #expect(helper.recorded.filter { $0 == preferences.command }.count == 2)
    #expect(helper.recorded.contains("FAN AUTO"))
}
@Test func automaticPreferencesNeverEnableManualControl() async {
    let helper = HelperStub()
    let control = session(helper, preferences: FanPreferences())
    await control.tick(); await control.suspend(); await control.resume(); await control.tick()
    #expect(helper.recorded.isEmpty)
}
@Test func watchdogFallbackIsNotOverriddenByHeartbeat() async {
    let helper = HelperStub()
    let s = session(helper)
    await s.tick(); helper.fallback("overtemperature")
    for _ in 0..<5 { await s.tick() }
    #expect(helper.recorded.filter { $0.hasPrefix("FAN CURVE") }.count == 1)
    var reapplied = curve(); reapplied.revision = "reapply"
    await s.settingsChanged(reapplied); await s.tick()
    #expect(helper.recorded.filter { $0.hasPrefix("FAN CURVE") }.count == 2)
}
@Test func hardwareRejectionsHaveBoundedRetries() async {
    let helper = HelperStub(rejection: true)
    let control = session(helper)
    for _ in 0..<6 { await control.tick() }
    #expect(helper.recorded.filter { $0.hasPrefix("FAN CURVE") }.count == 3)
}
@Test func fixedPolicySurvivesMonitorRestart() async {
    let helper = HelperStub()
    var preferences = FanPreferences(); preferences.mode = "fixed"; preferences.rpm = 3200
    await session(helper, preferences: preferences).tick()
    let restarted = session(helper, preferences: preferences)
    await restarted.tick(); await restarted.tick()
    #expect(helper.recorded.filter { $0 == "FAN RPM 3200" }.count == 2)
}
@Test func helperRestartIsDifferentFromThermalFallback() async {
    let helper = HelperStub()
    let control = session(helper)
    await control.tick(); helper.restart()
    await control.tick(); await control.tick()
    #expect(helper.recorded.filter { $0.hasPrefix("FAN CURVE") }.count == 2)
}
@Test func typedStatusRejectsMalformedAndSupportsOldVersion() {
    #expect(FanStatus("ERR permission") == nil)
    #expect(FanStatus("OK rpm=1000") == nil)
    #expect(FanStatus("OK version=7 policy=0")?.version == 7)
    #expect(FanStatus("OK version=8 policy=2 target=nan")?.target == nil)
}
@Test func oldHelperCannotRunUncappedCurve() async {
    let helper = HelperStub(); helper.oldVersion()
    let control = session(helper)
    for _ in 0..<4 { await control.tick() }
    #expect(!helper.recorded.contains { $0.hasPrefix("FAN CURVE") })
}
@Test func reconnectAfterHelperCrashRequiresNewStartupSession() async {
    let helper = HelperStub()
    let s = session(helper)
    await s.tick(); helper.disconnect(); await s.tick()
    helper.restart(); await s.tick()
    #expect(helper.recorded.filter { $0.hasPrefix("FAN CURVE") }.count == 2)
}
@Test func monitorSettingsDecodeLegacyAndValidateLayout() throws {
    let data = Data(#"{"order":["cpu","cpu"],"enabled":[],"interval":0}"#.utf8)
    let settings = try JSONDecoder().decode(MonitorSettings.self, from: data)
    #expect(Set(settings.order).count == StatusMetric.allCases.count)
    #expect(settings.enabled == [.cpu])
    #expect(settings.interval == 1)
}
@Test func preferencesMigrateAndClampOldRPM() throws {
    let data = Data(#"{"mode":"fixed","rpm":4900,"sensor":"Tp0b","start":45,"end":75}"#.utf8)
    let value = try JSONDecoder().decode(FanPreferences.self, from: data)
    #expect(value.rpm == 4200)
    #expect(value.command == "FAN RPM 4200")
    #expect(throws: (any Error).self) { try JSONDecoder().decode(FanPreferences.self, from: Data(#"{"schema":2}"#.utf8)) }
}
@Test func curveReachesCapAndNeverExceedsHardwareMaximum() {
    var state = MCFanCurve()
    for step in 0..<100 {
        let rpm = mc_fan_curve_step(&state, 80, 1000, 4900, 45, 75, Double(step))
        #expect(rpm == 4200)
    }
    state = MCFanCurve()
    #expect(mc_fan_curve_step(&state, 80, 1000, 3500, 45, 75, 0) == 3500)
}
@Test func curveHysteresisAndCoolingHoldPreventOscillation() {
    var state = MCFanCurve()
    _ = mc_fan_curve_step(&state, 75, 1000, 4900, 45, 75, 0)
    for time in 1...7 {
        #expect(mc_fan_curve_step(&state, 60, 1000, 4900, 45, 75, Double(time)) == 4200)
    }
    var previous = state.target
    for time in 8...60 {
        let rpm = mc_fan_curve_step(&state, 60, 1000, 4900, 45, 75, Double(time))
        #expect(rpm <= previous && previous - rpm <= 80.001)
        previous = rpm
    }
    #expect(previous < 3000)
    let hot = mc_fan_curve_step(&state, 76, 1000, 4900, 45, 75, 61)
    #expect(hot == 4200)
}
@Test func curveInvalidInputsCannotProduceHardwareCommands() {
    var state = MCFanCurve()
    #expect(mc_fan_curve_step(&state, .nan, 1000, 4900, 45, 75, 0).isNaN)
    #expect(mc_fan_curve_step(&state, 85, 1000, 4900, 45, 75, 0).isNaN)
    #expect(mc_fan_curve_step(&state, 60, 4500, 4900, 45, 75, 0).isNaN)
}

@Test func sensorsRecoverAfterFirstConnectionFailureWithBackoff() {
    var opens = 0, now = 0.0
    let sensors = HardwareSensors(open: { opens += 1; return opens == 1 ? 0 : 1 }, close: { _ in }, read: { connection, key in
        guard connection != 0 else { return nil }
        if key.hasPrefix("T") { return 50 }
        return 1200
    }, clock: { now })
    #expect(sensors.values().fan == nil)
    now = 1; _ = sensors.values()
    #expect(opens == 1)
    now = 3
    #expect(sensors.values().fan == 1200)
    #expect(opens == 2)
    sensors.reset(); _ = sensors.values()
    #expect(opens == 3)
}

@Test func curveWritesLessOftenUnderTemperatureJitter() {
    var curve = MCFanCurve(), oldTarget = 0.0, newTarget = 0.0
    var oldWrites = 0, newWrites = 0
    for time in 0..<240 {
        let temperature = 60 + sin(Double(time) * .pi / 3) * 0.8
        let linear = 1000 + (temperature - 45) / 30 * 3200
        if abs(linear - oldTarget) >= 50 { oldWrites += 1; oldTarget = linear }
        let smooth = mc_fan_curve_step(&curve, temperature, 1000, 4900, 45, 75, Double(time))
        if abs(smooth - newTarget) >= 50 { newWrites += 1; newTarget = smooth }
    }
    #expect(oldWrites > 100)
    #expect(newWrites < oldWrites / 4)
}

@Test func missedPreferenceNotificationIsRecoveredByPeriodicReconciliation() async {
    let helper = HelperStub()
    var fixed = curve(); fixed.mode = "fixed"; fixed.rpm = 2500
    let replacement = fixed
    let control = FanControlSession(preferences: curve(), reloadPreferences: { replacement }, persist: { _ in }, request: helper.request)
    for _ in 0..<4 { await control.tick() }
    #expect(helper.recorded.contains("FAN RPM 2500"))
}

@Test func duplicatePreferenceNotificationDoesNotReapplyHardwarePolicy() async {
    let helper = HelperStub(), value = curve()
    let control = session(helper, preferences: value)
    await control.tick()
    await control.settingsChanged(value)
    await control.tick()
    #expect(helper.recorded.filter { $0.hasPrefix("FAN CURVE") }.count == 1)
}

@Test func switchingToAutomaticRequiresHelperReadback() async {
    let helper = HelperStub(), control = session(helper)
    await control.tick()
    var automatic = FanPreferences(); automatic.revision = "auto-test"
    await control.settingsChanged(automatic)
    await control.tick()
    let observation = await control.observation()
    #expect(observation.0?.policy == 0 && observation.0?.mode == "auto")
    #expect(helper.recorded.filter { $0 == "FAN AUTO" }.count == 1)
    let count = helper.recorded.count
    await control.tick()
    #expect(helper.recorded.count == count)
}
