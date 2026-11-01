import Foundation

public struct FanStatus: Codable, Sendable, Equatable {
    public let version: Int
    public let policy: Int
    public let mode: String?
    public let session: String?
    public let policyID: String?
    public let reason: String
    public let event: Date?
    public let supported: Bool
    public let target: Double?
    public let rpm: Double?
    public let cap: Double?
    public let lease: Double?
    public init?(_ raw: String) {
        guard raw.hasPrefix("OK ") else { return nil }
        var fields: [String: String] = [:]
        for part in raw.split(separator: " ").dropFirst() {
            let pair = part.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { fields[String(pair[0])] = String(pair[1]) }
        }
        guard let version = fields["version"].flatMap(Int.init), let policy = fields["policy"].flatMap(Int.init) else { return nil }
        self.version = version; self.policy = policy
        mode = fields["mode"]
        session = fields["session"]; policyID = fields["policy_id"]
        reason = fields["reason"] ?? "unknown"
        event = fields["event"].flatMap(Double.init).map { Date(timeIntervalSince1970: $0) }
        supported = fields["supported"] == "1"
        func number(_ key: String) -> Double? {
            guard let value = fields[key].flatMap(Double.init), value.isFinite else { return nil }; return value
        }
        target = number("target"); rpm = number("rpm"); cap = number("cap"); lease = number("lease")
    }
    public var controller: String {
        if policy == 0, mode == "manual" { return "其他控制器或硬件手动模式" }
        if policy > 0, mode == "auto" { return "系统已切换自动，正在核对" }
        return policy == 2 ? "Cherry blossom · 温度曲线" : policy == 1 ? "Cherry blossom · 固定转速" : policy == 0 ? "macOS 系统自动" : "正在恢复系统自动"
    }
    public var reasonText: String {
        switch reason {
        case "startup": "权限助手重新启动"
        case "applied": "已应用控制方案"
        case "requested_auto": "已请求系统自动"
        case "overtemperature": "CPU 热区达到 85°C，已交还系统"
        case "heartbeat_timeout": "监控心跳超过 15 秒未更新"
        case "invalid_sensor", "sensor_unavailable": "温度读数异常或暂不可用"
        case "fan_stalled": "风扇转速读数异常"
        case "control_lost": "手动控制被系统或其他软件切换"
        case "write_failed": "硬件未确认转速写入"
        case "range_unavailable": "无法读取硬件转速范围"
        case "smc_unavailable": "SMC 连接暂不可用，等待重连"
        case "helper_stopped": "权限助手已停止"
        default: "助手尚未提供原因"
        }
    }
}

public struct FanRuntimeState: Codable, Equatable, Sendable {
    public var phase = "waiting"
    public var detail = "等待权限助手"
    public var changed = Date()
    public var appliedRevision: String?
    public var lastFallback: String?
    public var fallbackDate: Date?
    public init() {}
    public static let file = FanPreferences.file.deletingLastPathComponent().appendingPathComponent("fan-runtime.json")
    public static func load() -> Self {
        guard let data = try? ConfigurationFile.read(file), let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }; return value
    }
    public func save() {
        do {
            try FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(self).write(to: Self.file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.file.path)
        } catch { NSLog("Fan runtime state: %@", error.localizedDescription) }
    }
}
