import Foundation

public enum Format {
    public static func bytes(_ count: Int64) -> String {
        if count == 0 { return "0 KB" }
        return ByteCountFormatter.string(fromByteCount: count, countStyle: .decimal)
    }
    public static func memory(_ count: UInt64) -> String { count == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .memory) }
    public static func rate(_ count: Double) -> String { "\(bytes(Int64(max(0, count))))/s" }
}

public struct VolumeInfo: Codable, Identifiable, Sendable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let total: Int64
    public let free: Int64
    public let external: Bool
    public let physicalDisk: String
    public let connection: String
    public var containerID: String?
    public let smart: String
    public init(name: String, path: String, total: Int64, free: Int64, external: Bool, physicalDisk: String, connection: String, smart: String) {
        self.name = name; self.path = path; self.total = total; self.free = free
        self.external = external; self.physicalDisk = physicalDisk; self.connection = connection; self.smart = smart
    }
    public var usedFraction: Double { total > 0 ? Double(total - free) / Double(total) : 0 }
}

public struct DiskCounters: Codable, Sendable {
    public var read: UInt64 = 0
    public var write: UInt64 = 0
    public var readErrors: UInt64 = 0
    public var writeErrors: UInt64 = 0
}

public struct DiskRate: Codable, Sendable {
    public init(read: Double = 0, write: Double = 0, readErrors: UInt64 = 0, writeErrors: UInt64 = 0) { self.read = read; self.write = write; self.readErrors = readErrors; self.writeErrors = writeErrors }
    public var read: Double = 0
    public var write: Double = 0
    public var readErrors: UInt64 = 0
    public var writeErrors: UInt64 = 0
}

public struct MetricPoint: Identifiable, Sendable {
    public init(cpu: Double, memory: Double, gpu: Double = 0, download: Double = 0, upload: Double = 0, date: Date = Date(), networkReady: Bool = true) { self.cpu = cpu; self.memory = memory; self.gpu = gpu; self.download = download; self.upload = upload; self.date = date; self.networkReady = networkReady }
    public let id = UUID()
    public let date: Date
    public let cpu: Double
    public let memory: Double
    public let gpu: Double
    public let download: Double
    public let upload: Double
    public let networkReady: Bool
}

public struct MachineSnapshot: Codable, Sendable {
    public init() {}
    public var gpu: Double?
    public var temperature: Double?
    public var fanRPM: Double?
    public var fanCount: Int?
    public var coreUsageUpdated: Date?
    public var fanMinRPM: Double?
    public var fanMaxRPM: Double?
    public var fanTargetRPM: Double?
    public var fanMode: String?
    public var fanControlStatus: FanStatus?
    public var helperRoundTripMilliseconds: Double?
    public var sensorReadMilliseconds: Double?
    public var cpu: Double = 0
    public var memoryUsed: UInt64 = 0
    public var memoryTotal: UInt64 = ProcessInfo.processInfo.physicalMemory
    public var swapUsed: UInt64 = 0
    public var download: Double = 0
    public var upload: Double = 0
    public var volumes: [VolumeInfo] = []
    public var volumesUpdated: Date?
    public var volumeIssue: String?
    public var diskRates: [String: DiskRate] = [:]
    public var updated = Date()
    public var cpuReady = false
    public var memory: MemoryBreakdown?
    public var thermalReadings: [ThermalReading]?
    public var interfaces: [NetworkInterface]?
    public var coreUsage: [Double]?
    public var monitorPaused: Bool?
    public var metricIssues: [String: String]?
    public var networkReady: Bool?
    public var sampleInterval: Double?
    public var controlTemperature: Double? { thermalReadings?.map(\.celsius).max() }
    public func issue(for metric: String) -> String? { metricIssues?[metric] }
    public var memoryFraction: Double { memoryTotal > 0 ? Double(memoryUsed) / Double(memoryTotal) : 0 }
}

public struct FileEntry: Identifiable, Sendable {
    public init(url: URL, size: Int64) { self.url = url; self.size = size }
    public var id: String { url.path }
    public let url: URL
    public let size: Int64
    public var name: String { url.lastPathComponent }
}

public struct SpaceResult: Sendable {
    public init() {}
    public var files: [FileEntry] = []
    public var folders: [FileEntry] = []
    public var total: Int64 = 0
    public var count = 0
    public var skipped = 0
    public var cancelled = false
    public var issues: [String] = []
    public var folderCount = 0
}

public struct CleanupItem: Identifiable, Sendable {
    public init(name: String, detail: String, url: URL, size: Int64, skipped: Int) { self.name = name; self.detail = detail; self.url = url; self.size = size; self.skipped = skipped }
    public var id: String { url.path }
    public let name: String
    public let detail: String
    public let url: URL
    public let size: Int64
    public let skipped: Int
}

public struct InstalledApp: Identifiable, Sendable {
    public init(name: String, bundleID: String, version: String, url: URL) { self.name = name; self.bundleID = bundleID; self.version = version; self.url = url }
    public var id: String { url.path }
    public let name: String
    public let bundleID: String
    public let version: String
    public let url: URL
}

public struct RemovalItem: Identifiable, Sendable {
    public init(name: String, url: URL, size: Int64) { self.name = name; self.url = url; self.size = size }
    public var id: String { url.path }
    public let name: String
    public let url: URL
    public let size: Int64
}

public struct RemovalPlan: Identifiable, Sendable {
    public init(title: String, items: [RemovalItem]) { self.title = title; self.items = items }
    public let id = UUID()
    public let title: String
    public let items: [RemovalItem]
}
