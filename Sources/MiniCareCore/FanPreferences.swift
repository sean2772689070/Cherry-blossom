import Foundation

public struct FanPreferences: Codable, Equatable, Sendable {
    public static let maximumRPM = 4200.0
    public var schema = 1
    public var revision = "legacy"
    public var mode = "auto"
    public var rpm = 3000.0
    public var sensor = "Tp0b"
    public var start = 45.0
    public var end = 75.0
    public init() {}
    enum CodingKeys: String, CodingKey { case schema, revision, mode, rpm, sensor, start, end }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schema = try values.decodeIfPresent(Int.self, forKey: .schema) ?? 1
        guard schema == 1 else { throw DecodingError.dataCorruptedError(forKey: .schema, in: values, debugDescription: "Unsupported fan configuration") }
        revision = try values.decodeIfPresent(String.self, forKey: .revision) ?? "legacy"
        mode = try values.decodeIfPresent(String.self, forKey: .mode) ?? "auto"
        rpm = try values.decodeIfPresent(Double.self, forKey: .rpm) ?? 3000
        sensor = try values.decodeIfPresent(String.self, forKey: .sensor) ?? "MAX"
        start = try values.decodeIfPresent(Double.self, forKey: .start) ?? 45
        end = try values.decodeIfPresent(Double.self, forKey: .end) ?? 75
        guard ["auto", "fixed", "curve"].contains(mode), rpm.isFinite, start.isFinite, end.isFinite,
              rpm >= 500, start >= 30, end <= 80, end - start >= 10 else {
            throw DecodingError.dataCorruptedError(forKey: .mode, in: values, debugDescription: "Invalid fan configuration")
        }
        rpm = min(rpm, Self.maximumRPM)
    }
    public var title: String { mode == "curve" ? "温度曲线" : mode == "fixed" ? "固定 \(Int(min(Self.maximumRPM, max(500, rpm.isFinite ? rpm : 3000)))) RPM" : "系统自动" }
    public static let changed = Notification.Name("local.sean.MiniCare.fanChanged")
    public static let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MiniCare/fan.json")
    public var command: String {
        switch mode {
        case "fixed": "FAN RPM \(Int(min(Self.maximumRPM, max(500, rpm.isFinite ? rpm : 3000))))"
        case "curve": "FAN CURVE MAX \(Int(min(65, max(30, start.isFinite ? start : 45)))) \(Int(min(80, max(50, end.isFinite ? end : 75))))"
        default: "FAN AUTO"
        }
    }
    public static func load() -> Self {
        ConfigurationFile.load(Self.self, at: file).value ?? Self()
    }
    public static var loadIssue: String? { ConfigurationFile.load(Self.self, at: file).issue }

    public func save() throws {
        try FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var value = self
        value.revision = UUID().uuidString
        value.rpm = min(value.rpm, Self.maximumRPM)
        // Validate before replacing a previously working configuration.
        let data = try JSONEncoder().encode(value)
        _ = try JSONDecoder().decode(Self.self, from: data)
        try ConfigurationFile.write(data, to: Self.file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.file.path)
        DistributedNotificationCenter.default().postNotificationName(Self.changed, object: nil, userInfo: nil, deliverImmediately: true)
    }
}
