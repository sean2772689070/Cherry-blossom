import Foundation
import CoreGraphics

public struct MouseToolsSettings: Codable, Sendable, Equatable {
    public var enabled = false
    public var reverseHorizontal = true
    public var reverseVertical = true
    public var smoothHorizontal = true
    public var smoothVertical = true
    public var speed = 2.7
    public var step = 33.6
    public var duration = 4.35
    public var deadZone = 1.0
    public var toggleKey: Int64 = 56
    public var dashKey: Int64 = 58
    public var blockKey: Int64 = 55
    public var excludedBundleIDs: [String] = []
    public init() {}
}
public struct CompanionSettings: Codable, Sendable, Equatable {
    public var schema = 1
    public var revision = "legacy"
    public var mouse = MouseToolsSettings()
    public init() {}
    enum CodingKeys: String, CodingKey { case schema, revision, mouse }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decodeIfPresent(Int.self, forKey: .schema) ?? 1
        guard schema == 1 else { throw DecodingError.dataCorruptedError(forKey: .schema, in: c, debugDescription: "Unsupported tool settings") }
        revision = try c.decodeIfPresent(String.self, forKey: .revision) ?? "legacy"
        mouse = try c.decodeIfPresent(MouseToolsSettings.self, forKey: .mouse) ?? MouseToolsSettings()
        guard mouse.speed.isFinite, mouse.step.isFinite, mouse.duration.isFinite, mouse.deadZone.isFinite,
              (0.1...5).contains(mouse.speed), (1...100).contains(mouse.step), (0.5...10).contains(mouse.duration), (0...100).contains(mouse.deadZone), mouse.excludedBundleIDs.count <= 500 else {
            throw DecodingError.dataCorruptedError(forKey: .mouse, in: c, debugDescription: "Invalid mouse configuration")
        }
    }
    public static var fileURL: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MiniCare/Tools/companion.json") }
    public static func load() -> Self {
        ToolConfigurationFile.load(Self.self, at: fileURL).value ?? Self()
    }
    public func save() throws {
        try FileManager.default.createDirectory(at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var value = self; value.revision = UUID().uuidString
        try ToolConfigurationFile.write(JSONEncoder().encode(value), to: Self.fileURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.fileURL.path)
    }
    public var requiresResident: Bool { mouse.enabled }
}

/// A bounded impulse reservoir. The event loop runs only until all emitted
/// integer deltas have drained; it never polls a stationary mouse.
public struct ScrollAccumulator: Sendable {
    public private(set) var x: Double = 0
    public private(set) var y: Double = 0
    private var fractionX: Double = 0
    private var fractionY: Double = 0
    public init() {}
    public mutating func add(x: Double, y: Double) { self.x = min(2000, max(-2000, self.x + x)); self.y = min(2000, max(-2000, self.y + y)) }
    public mutating func reset() { x = 0; y = 0; fractionX = 0; fractionY = 0 }
    public mutating func tick(elapsed: Double, duration: Double) -> (Int32, Int32, Bool) {
        let alpha = 1 - exp(-min(0.05, max(0.001, elapsed)) / max(0.015, min(0.35, duration)))
        let dx = x * alpha, dy = y * alpha
        x -= dx; y -= dy; fractionX += dx; fractionY += dy
        let outputX = Int32(fractionX.rounded(.towardZero)), outputY = Int32(fractionY.rounded(.towardZero))
        fractionX -= Double(outputX); fractionY -= Double(outputY)
        let active = abs(x) > 0.2 || abs(y) > 0.2
        if !active { reset() }
        return (outputX, outputY, active)
    }
}
