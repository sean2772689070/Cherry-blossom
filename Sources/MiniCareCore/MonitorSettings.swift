import Foundation

public enum StatusMetric: String, CaseIterable, Codable, Identifiable, Sendable {
    case cpu, gpu, memory, disk, temperature, fan, network
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .cpu: "CPU"
        case .gpu: "GPU"
        case .memory: "MEM"
        case .disk: "SSD"
        case .temperature: "TEMP"
        case .fan: "RPM"
        case .network: "NET"
        }
    }
    public var name: String {
        switch self {
        case .cpu: "CPU 使用率"
        case .gpu: "GPU 使用率"
        case .memory: "内存使用率"
        case .disk: "磁盘空间使用率"
        case .temperature: "CPU 温度"
        case .fan: "风扇转速"
        case .network: "上传与下载速度"
        }
    }
}

public struct MonitorSettings: Codable, Equatable, Sendable {
    public var schema = 1
    public var revision = "legacy"
    public var order: [StatusMetric] = StatusMetric.allCases
    public var enabled: Set<StatusMetric> = Set(StatusMetric.allCases)
    public var interval: Double = 2
    public var diskPath = "/System/Volumes/Data"
    public var compact = false
    public var maximumWidth: Double = 320
    public var showLabels = true
    public var separators = true
    public var accentColor = false
    public init() {}
    enum CodingKeys: String, CodingKey { case schema, revision, order, enabled, interval, diskPath, showLabels, separators, accentColor, compact, maximumWidth }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decodeIfPresent(Int.self, forKey: .schema) ?? 1
        guard schema == 1 else { throw DecodingError.dataCorruptedError(forKey: .schema, in: c, debugDescription: "Unsupported monitor settings") }
        revision = try c.decodeIfPresent(String.self, forKey: .revision) ?? "legacy"
        let requested = try c.decodeIfPresent([StatusMetric].self, forKey: .order) ?? StatusMetric.allCases
        var seen: Set<StatusMetric> = []
        order = (requested + StatusMetric.allCases).filter { seen.insert($0).inserted }
        enabled = try c.decodeIfPresent(Set<StatusMetric>.self, forKey: .enabled) ?? Set(StatusMetric.allCases)
        if enabled.isEmpty { enabled = [.cpu] }
        let seconds = try c.decodeIfPresent(Double.self, forKey: .interval) ?? 2
        interval = seconds.isFinite ? min(10, max(1, seconds)) : 2
        diskPath = try c.decodeIfPresent(String.self, forKey: .diskPath) ?? "/System/Volumes/Data"
        compact = try c.decodeIfPresent(Bool.self, forKey: .compact) ?? false
        let width = try c.decodeIfPresent(Double.self, forKey: .maximumWidth) ?? 320
        maximumWidth = width.isFinite ? min(800, max(120, width)) : 320
        showLabels = try c.decodeIfPresent(Bool.self, forKey: .showLabels) ?? true
        separators = try c.decodeIfPresent(Bool.self, forKey: .separators) ?? true
        accentColor = try c.decodeIfPresent(Bool.self, forKey: .accentColor) ?? false
    }
    public static let changedNotification = Notification.Name("local.sean.MiniCare.settingsChanged")
    public static let quitNotification = Notification.Name("local.sean.MiniCare.quitAll")
    public static let preferencesURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/MiniCare/monitor.json")
    public static func load() -> Self {
        ConfigurationFile.load(Self.self, at: preferencesURL).value ?? Self()
    }
    public func save() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Self.preferencesURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var value = self; value.revision = UUID().uuidString
        try ConfigurationFile.write(JSONEncoder().encode(value), to: Self.preferencesURL)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.preferencesURL.path)
        DistributedNotificationCenter.default().postNotificationName(Self.changedNotification, object: nil, userInfo: nil, deliverImmediately: true)
    }
}
