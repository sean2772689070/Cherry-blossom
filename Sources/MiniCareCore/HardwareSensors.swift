import Foundation
import IOKit
import CNativeSensors

final class HardwareSensors {
    private var connection: UInt32 = 0
    private var temperatureKeys: [String] = []
    private var fanKey: String?
    private var initialized = false
    private(set) var fanCount: Int?
    private var cachedGPU: Double?
    private var lastGPURead = -Double.infinity
    private var retryAfter = 0.0
    private var retryDelay = 2.0
    private var keyMetadata = SMCKeyMetadataCache()
    private var fanBounds: (minimum: Double?, maximum: Double?) = (nil, nil)
    private var lastFanBoundsRead = -Double.infinity
    private let openConnection: () -> UInt32
    private let closeConnection: (UInt32) -> Void
    private let injectedRead: ((UInt32, String) -> Double?)?
    private let clock: () -> Double
    init(open: @escaping () -> UInt32 = { mc_smc_open() },
         close: @escaping (UInt32) -> Void = { mc_smc_close($0) },
         read: ((UInt32, String) -> Double?)? = nil,
         clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        openConnection = open; closeConnection = close; injectedRead = read; self.clock = clock
    }
    func reset() {
        closeConnection(connection); connection = 0; initialized = false
        retryAfter = 0; retryDelay = 2; temperatureKeys = []; fanKey = nil; fanCount = nil
        cachedGPU = nil; lastGPURead = -Double.infinity
        keyMetadata.reset()
        fanBounds = (nil, nil); lastFanBoundsRead = -Double.infinity
    }

    deinit { closeConnection(connection) }

    private func read(_ key: String) -> Double? {
        if let injectedRead {
            guard let value = injectedRead(connection, key), value.isFinite else { return nil }; return value
        }
        let activeConnection = connection
        guard var metadata = keyMetadata.info(for: key, now: clock(), lookup: {
            var info = MCSMCKey()
            return key.withCString { mc_smc_key_info(activeConnection, $0, &info) } ? info : nil
        }) else { return nil }
        var value: Double = 0
        guard mc_smc_read_key(connection, &metadata, &value), value.isFinite else {
            keyMetadata.invalidate(key)
            return nil
        }
        return value
    }

    func values() -> (gpu: Double?, temperature: Double?, fan: Double?, fanMin: Double?, fanMax: Double?, fanTarget: Double?, fanMode: Double?, readings: [ThermalReading]) {
        let now = clock()
        if !initialized && now >= retryAfter {
            closeConnection(connection)
            connection = openConnection()
            keyMetadata.reset()
            fanBounds = (nil, nil); lastFanBoundsRead = -Double.infinity
            temperatureKeys = []; fanKey = nil; fanCount = nil
            // M4 CPU thermal-zone keys. Missing keys are excluded, never filled with zero.
            temperatureKeys = ["Te05", "Te0S", "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0Y", "Tp0b", "Tp0e"].filter {
                guard let value = read($0) else { return false }; return value > 5 && value < 130
            }
            if temperatureKeys.isEmpty, let value = read("TC0P"), value > 5 && value < 130 { temperatureKeys = ["TC0P"] }
            if let value = read("F0Ac"), value.isFinite && value >= 0 && value < 30000 { fanKey = "F0Ac" }
            if let value = read("FNum"), value >= 0, value <= 16, value.rounded() == value { fanCount = Int(value) }
            initialized = connection != 0 && !temperatureKeys.isEmpty && (fanKey != nil || fanCount == 0)
            retryAfter = now + retryDelay
            retryDelay = initialized ? 2 : min(60, retryDelay * 2)
        }
        let readings = temperatureKeys.compactMap { key -> ThermalReading? in
            guard let value = read(key), value > 5 && value < 130 else { return nil }
            return ThermalReading(key: key, celsius: value)
        }
        let fan = fanKey.flatMap(read).flatMap { $0 >= 0 && $0 < 30000 ? $0 : nil }
        if initialized && (readings.isEmpty || fan == nil && fanCount != 0) {
            initialized = false; retryAfter = now + 2
        }
        let temperature = readings.isEmpty ? nil : readings.reduce(0) { $0 + $1.celsius } / Double(readings.count)
        // Limits are hardware capabilities, not live telemetry. The privileged
        // helper still validates its own bounds on every control operation.
        if fanKey != nil && now - lastFanBoundsRead >= 60 {
            fanBounds = (read("F0Mn"), read("F0Mx")); lastFanBoundsRead = now
        }
        if now - lastGPURead >= 5 { cachedGPU = gpuUsage(); lastGPURead = now }
        return (cachedGPU, temperature, fan, fanBounds.minimum, fanBounds.maximum, fanKey == nil ? nil : read("F0Tg"), fanKey == nil ? nil : read("F0Md"), readings)
    }

    private func gpuUsage() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var maximum: Double?
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            if let stats = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any],
               let value = (stats["Device Utilization %"] as? NSNumber)?.doubleValue, value >= 0 && value <= 100 {
                maximum = max(maximum ?? value, value)
            }
        }
        return maximum
    }
}
