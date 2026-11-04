import Foundation
import IOKit

// Only topology is cached. Counter dictionaries are fetched on every sample so
// transfer rates retain the configured sampling resolution.
final class DiskCounterSampler {
    private struct Driver {
        let service: io_service_t
        let disks: [String]
    }
    private var drivers: [Driver] = []
    private var lastDiscovery = -Double.infinity
    private var needsDiscovery = true

    deinit { releaseDrivers() }

    func reset() {
        releaseDrivers()
        lastDiscovery = -Double.infinity
        needsDiscovery = true
    }

    func values(now: Double, forceTopology: Bool = false) -> [String: DiskCounters] {
        if forceTopology || now - lastDiscovery >= 60 || (needsDiscovery && now - lastDiscovery >= 5) {
            discover()
            lastDiscovery = now
        }
        var result: [String: DiskCounters] = [:]
        for driver in drivers {
            guard let stats = IORegistryEntryCreateCFProperty(driver.service, "Statistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any] else {
                needsDiscovery = true
                continue
            }
            func number(_ key: String) -> UInt64 { (stats[key] as? NSNumber)?.uint64Value ?? 0 }
            let counters = DiskCounters(read: number("Bytes (Read)"), write: number("Bytes (Write)"),
                                        readErrors: number("Errors (Read)"), writeErrors: number("Errors (Write)"))
            for disk in driver.disks { result[disk] = counters }
        }
        return result
    }

    private func releaseDrivers() {
        for driver in drivers { IOObjectRelease(driver.service) }
        drivers.removeAll(keepingCapacity: true)
    }

    private func discover() {
        releaseDrivers()
        needsDiscovery = false
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iterator) == KERN_SUCCESS else {
            needsDiscovery = true
            return
        }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            var children: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(service, kIOServicePlane, &children) == KERN_SUCCESS else {
                IOObjectRelease(service)
                continue
            }
            var disks: [String] = []
            while case let child = IOIteratorNext(children), child != 0 {
                defer { IOObjectRelease(child) }
                if let bsd = IORegistryEntryCreateCFProperty(child, "BSD Name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String {
                    disks.append(bsd)
                }
            }
            IOObjectRelease(children)
            if disks.isEmpty { IOObjectRelease(service) }
            else { drivers.append(Driver(service: service, disks: disks)) }
        }
        needsDiscovery = drivers.isEmpty
    }
}
