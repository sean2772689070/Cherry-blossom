import Foundation
import Darwin

public struct MemoryBreakdown: Codable, Sendable {
    public var valid = true
    public var app: UInt64
    public var wired: UInt64
    public var compressed: UInt64
    public var cached: UInt64
    public var free: UInt64
    public var pressure: Int?
    public var used: UInt64 { app + wired + compressed }
}

public struct ThermalReading: Codable, Sendable, Identifiable {
    public var id: String { key }
    public let key: String
    public let celsius: Double
}

public struct NetworkInterface: Codable, Sendable, Identifiable {
    public var id: String { name }
    public let name: String
    public let received: UInt64
    public let sent: UInt64
    public let download: Double
    public let upload: Double
}

public struct MachineProfile: Sendable {
    public let chip: String
    public let model: String
    public let cores: Int
    public let performanceCores: Int
    public let efficiencyCores: Int
    public let memory: UInt64
    public let operatingSystem: String
    public static func read() -> Self {
        func string(_ key: String) -> String {
            var size = 0
            guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 0 else { return "不可用" }
            var data = [CChar](repeating: 0, count: size)
            guard sysctlbyname(key, &data, &size, nil, 0) == 0 else { return "不可用" }
            return String(decoding: data.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        func integer(_ key: String) -> Int {
            var number: Int32 = 0, size = MemoryLayout<Int32>.size
            return sysctlbyname(key, &number, &size, nil, 0) == 0 ? Int(number) : 0
        }
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return Self(chip: string("machdep.cpu.brand_string"), model: string("hw.model"), cores: ProcessInfo.processInfo.processorCount,
                    performanceCores: integer("hw.perflevel0.physicalcpu"), efficiencyCores: integer("hw.perflevel1.physicalcpu"),
                    memory: ProcessInfo.processInfo.physicalMemory, operatingSystem: "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")
    }
}
