import Foundation
import Darwin
import IOKit
import CNativeSensors

public enum SystemCommand {
    public static func data(_ executable: String, _ arguments: [String], timeout: TimeInterval = 10, outputLimit: Int = 8 * 1024 * 1024) -> Data? {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let fd = pipe.fileHandleForReading.fileDescriptor
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        defer { try? pipe.fileHandleForReading.close() }
        let deadline = ProcessInfo.processInfo.systemUptime + max(0.1, timeout)
        var output = Data(), buffer = [UInt8](repeating: 0, count: 16384), ended = false, failed = false
        while !ended {
            if Task.isCancelled || ProcessInfo.processInfo.systemUptime >= deadline { failed = true; break }
            var poller = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
            _ = poll(&poller, 1, 50)
            while true {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count == 0 { ended = true; break }
                if count < 0 { if errno != EAGAIN && errno != EINTR { failed = true; ended = true }; break }
                guard output.count <= outputLimit - count else { failed = true; ended = true; break }
                output.append(contentsOf: buffer.prefix(count))
                if ProcessInfo.processInfo.systemUptime >= deadline { failed = true; ended = true; break }
            }
        }
        if failed || process.isRunning {
            if failed && process.isRunning { process.terminate() }
            let stop = ProcessInfo.processInfo.systemUptime + (failed ? 0.5 : max(0, deadline - ProcessInfo.processInfo.systemUptime))
            while process.isRunning && ProcessInfo.processInfo.systemUptime < stop { Thread.sleep(forTimeInterval: 0.01) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL); failed = true }
        }
        process.waitUntilExit()
        return !failed && process.terminationStatus == 0 ? output : nil
    }
    public static func plist(_ executable: String, _ arguments: [String]) -> [String: Any] {
        guard let data = data(executable, arguments),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return [:] }
        return plist
    }
}

public actor Sensors {
    private let volumeLoader: (@Sendable () -> [VolumeInfo])?
    public init(volumeLoader: (@Sendable () -> [VolumeInfo])? = nil) { self.volumeLoader = volumeLoader }
    private let hardware = HardwareSensors()
    private var previousCPU: [UInt64]?
    private var previousCores: [[UInt64]]?
    private var previousNetwork: [String: (UInt64, UInt64)] = [:]
    private var previousDisks: [String: DiskCounters] = [:]
    private var lastTime: TimeInterval?
    private var cachedVolumes: [VolumeInfo] = []
    private var lastVolumeRefresh = Date.distantPast
    private var lastTopologyRefresh = Date.distantPast
    private var volumeTask: Task<Void, Never>?
    private var volumeGeneration = 0
    private var volumeError: String?
    private var cpuAvailable = false

    public func snapshot(forceVolumes: Bool = false) -> MachineSnapshot {
        var result = MachineSnapshot()
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = lastTime.map { max(0.1, now - $0) } ?? 1
        let hadCPU = previousCPU != nil
        result.cpu = cpuUsage()
        result.cpuReady = hadCPU && cpuAvailable
        var issues: [String: String] = [:]
        if !result.cpuReady { issues["cpu"] = cpuAvailable ? "等待第二次采样建立 CPU 基线" : "系统 CPU 统计调用失败" }
        result.coreUsage = coreUsage()
        let memory = memoryUsage()
        result.memory = memory.0
        result.memoryUsed = memory.0.used
        result.swapUsed = memory.1
        let hardwareStart = ProcessInfo.processInfo.systemUptime
        let hardwareValues = hardware.values()
        result.sensorReadMilliseconds = (ProcessInfo.processInfo.systemUptime - hardwareStart) * 1000
        result.gpu = hardwareValues.gpu
        result.temperature = hardwareValues.temperature
        result.fanRPM = hardwareValues.fan
        result.fanMinRPM = hardwareValues.fanMin
        result.fanMaxRPM = hardwareValues.fanMax
        result.fanTargetRPM = hardwareValues.fanTarget
        result.fanMode = hardwareValues.fanMode.map { $0 == 0 || $0 == 3 ? "自动" : $0 == 1 ? "手动" : "未知（\(Int($0))）" }
        result.thermalReadings = hardwareValues.readings
        if result.gpu == nil { issues["gpu"] = "图形驱动未提供 GPU 使用率" }
        if result.temperature == nil { issues["temperature"] = "未读到已识别的 CPU 热区，正在等待传感器恢复" }
        if result.fanRPM == nil { issues["fan"] = "当前未读到风扇转速，机型能力与连接状态待确认" }
        if !memory.0.valid { issues["memory"] = "系统内存统计调用失败" }
        let network = networkCounters()
        if lastTime != nil {
            for (name, value) in network {
                guard let old = previousNetwork[name] else { continue }
                if value.0 >= old.0 { result.download += Double(value.0 - old.0) / elapsed }
                if value.1 >= old.1 { result.upload += Double(value.1 - old.1) / elapsed }
            }
        }
        result.interfaces = network.sorted(by: { $0.key < $1.key }).map { name, value in
            let old = previousNetwork[name]
            return NetworkInterface(name: name, received: value.0, sent: value.1,
                                    download: old.map { value.0 >= $0.0 ? Double(value.0 - $0.0) / elapsed : 0 } ?? 0,
                                    upload: old.map { value.1 >= $0.1 ? Double(value.1 - $0.1) / elapsed : 0 } ?? 0)
        }
        result.networkReady = lastTime != nil && network.keys.contains { previousNetwork[$0] != nil }
        if network.isEmpty { issues["network"] = "未发现可读取且启用的 en 网络接口" }
        else if result.networkReady != true { issues["network"] = "等待第二次采样或新接口基线" }
        previousNetwork = network
        let disks = diskCounters()
        for (name, counters) in disks {
            var rate = DiskRate(readErrors: counters.readErrors, writeErrors: counters.writeErrors)
            if lastTime != nil, let old = previousDisks[name] {
                if counters.read >= old.read { rate.read = Double(counters.read - old.read) / elapsed }
                if counters.write >= old.write { rate.write = Double(counters.write - old.write) / elapsed }
            }
            result.diskRates[name] = rate
        }
        previousDisks = disks
        lastTime = now
        scheduleVolumes(force: forceVolumes)
        result.volumes = cachedVolumes
        result.volumesUpdated = lastVolumeRefresh == .distantPast ? nil : lastVolumeRefresh
        result.volumeIssue = volumeError
        result.metricIssues = issues
        return result
    }
    public func refreshVolumes() { scheduleVolumes(force: true) }
    private func scheduleVolumes(force: Bool) {
        if force { volumeGeneration += 1; lastTopologyRefresh = .distantPast }
        guard volumeTask == nil else { return }
        let topology = Date().timeIntervalSince(lastTopologyRefresh) > 3600
        guard topology || Date().timeIntervalSince(lastVolumeRefresh) > 30 else { return }
        let cached = cachedVolumes, generation = volumeGeneration, loader = volumeLoader
        volumeTask = Task.detached(priority: .utility) { [weak self] in
            let values = topology ? (loader?() ?? Self.volumes()) : cached.compactMap { volume -> VolumeInfo? in
                var stats = statfs()
                guard statfs(volume.path, &stats) == 0 else { return nil }
                var refreshed = VolumeInfo(name: volume.name, path: volume.path, total: Int64(stats.f_blocks) * Int64(stats.f_bsize), free: Int64(stats.f_bavail) * Int64(stats.f_bsize), external: volume.external, physicalDisk: volume.physicalDisk, connection: volume.connection, smart: volume.smart)
                refreshed.containerID = volume.containerID
                return refreshed
            }
            await self?.finishVolumes(values, topology: topology, generation: generation)
        }
    }
    private func finishVolumes(_ values: [VolumeInfo], topology: Bool, generation: Int) {
        volumeTask = nil
        guard generation == volumeGeneration else { scheduleVolumes(force: false); return }
        if values.isEmpty {
            volumeError = "磁盘信息暂不可用，保留上次数据"
            lastVolumeRefresh = Date() // back off instead of spawning a process every sample
            if topology { lastTopologyRefresh = Date().addingTimeInterval(-3570) }
        } else {
            cachedVolumes = values; volumeError = nil; lastVolumeRefresh = Date()
            if topology { lastTopologyRefresh = Date() }
        }
    }

    public func memoryOnly() -> MemoryBreakdown { memoryUsage().0 }

    public func resetRates() {
        hardware.reset()
        previousCPU = nil
        previousCores = nil
        previousNetwork = [:]
        previousDisks = [:]
        lastTime = nil
    }

    private func cpuUsage() -> Double {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        cpuAvailable = status == KERN_SUCCESS
        guard cpuAvailable else { previousCPU = nil; return 0 }
        let ticks = [UInt64(info.cpu_ticks.0), UInt64(info.cpu_ticks.1), UInt64(info.cpu_ticks.2), UInt64(info.cpu_ticks.3)]
        defer { previousCPU = ticks }
        guard let previousCPU else { return 0 }
        let delta = zip(ticks, previousCPU).map { $0 >= $1 ? $0 - $1 : 0 }
        let total = delta.reduce(0, +)
        return total > 0 ? 100 * (1 - Double(delta[2]) / Double(total)) : 0
    }

    private func coreUsage() -> [Double]? {
        var processorCount: natural_t = 0
        var pointer: processor_info_array_t?
        var count: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &processorCount, &pointer, &count) == KERN_SUCCESS, let pointer else { return nil }
        defer { mc_deallocate(pointer, UInt64(count) * UInt64(MemoryLayout<integer_t>.size)) }
        let ticks = (0..<Int(processorCount)).map { index in
            (0..<4).map { UInt64(UInt32(bitPattern: pointer[index * 4 + $0])) }
        }
        defer { previousCores = ticks }
        guard let previousCores, previousCores.count == ticks.count else { return nil }
        return zip(ticks, previousCores).map { current, previous in
            let deltas = zip(current, previous).map { $0 >= $1 ? $0 - $1 : 0 }
            let total = deltas.reduce(0, +)
            return total > 0 ? 100 * (1 - Double(deltas[Int(CPU_STATE_IDLE)]) / Double(total)) : 0
        }
    }

    private func memoryUsage() -> (MemoryBreakdown, UInt64) {
        var info = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        let page = UInt64(getpagesize())
        var pressure: Int32 = 0, pressureSize = MemoryLayout<Int32>.size
        let pressureAvailable = sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &pressureSize, nil, 0) == 0
        // Internal pages exclude file-backed cache. Purgeable memory can be reclaimed.
        let appPages = UInt64(info.internal_page_count) > UInt64(info.purgeable_count) ? UInt64(info.internal_page_count) - UInt64(info.purgeable_count) : 0
        let memory = MemoryBreakdown(valid: status == KERN_SUCCESS, app: status == KERN_SUCCESS ? appPages * page : 0,
                                     wired: UInt64(info.wire_count) * page, compressed: UInt64(info.compressor_page_count) * page,
                                     cached: (UInt64(info.external_page_count) + UInt64(info.purgeable_count)) * page,
                                     free: UInt64(info.free_count) * page, pressure: pressureAvailable ? Int(pressure) : nil)
        var swap = xsw_usage(), size = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &size, nil, 0)
        return (memory, swap.xsu_used)
    }

    private func networkCounters() -> [String: (UInt64, UInt64)] {
        var values = [MCNetworkInterface](repeating: MCNetworkInterface(), count: 64)
        let count = mc_network_interfaces(&values, Int32(values.count))
        guard count > 0 else { return [:] }
        var result: [String: (UInt64, UInt64)] = [:]
        for index in 0..<Int(count) {
            var value = values[index]
            let name = withUnsafePointer(to: &value.name) { $0.withMemoryRebound(to: CChar.self, capacity: 32) { String(cString: $0) } }
            result[name] = (value.received, value.sent)
        }
        return result
    }

    private func diskCounters() -> [String: DiskCounters] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iterator) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(iterator) }
        var result: [String: DiskCounters] = [:]
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let stats = IORegistryEntryCreateCFProperty(service, "Statistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any] else { continue }
            var children: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(service, kIOServicePlane, &children) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(children) }
            while case let child = IOIteratorNext(children), child != 0 {
                defer { IOObjectRelease(child) }
                guard let bsd = IORegistryEntryCreateCFProperty(child, "BSD Name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String else { continue }
                func number(_ key: String) -> UInt64 { (stats[key] as? NSNumber)?.uint64Value ?? 0 }
                result[bsd] = DiskCounters(read: number("Bytes (Read)"), write: number("Bytes (Write)"), readErrors: number("Errors (Read)"), writeErrors: number("Errors (Write)"))
            }
        }
        return result
    }

    private static func volumes() -> [VolumeInfo] {
        var paths = ["/System/Volumes/Data"]
        if let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsLocalKey, .volumeIsInternalKey], options: [.skipHiddenVolumes]) {
            paths += mounted.filter {
                let values = try? $0.resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsInternalKey])
                return values?.volumeIsLocal == true && values?.volumeIsInternal == false && $0.path.hasPrefix("/Volumes/")
            }.map(\.path)
        }
        var seen = Set<String>()
        return paths.compactMap { path in
            let info = SystemCommand.plist("/usr/sbin/diskutil", ["info", "-plist", path])
            guard info["BusProtocol"] as? String != "Disk Image" else { return nil }
            guard let id = info["VolumeUUID"] as? String, seen.insert(id).inserted else { return nil }
            let external = !(info["Internal"] as? Bool ?? true)
            let stores = info["APFSPhysicalStores"] as? [[String: Any]] ?? []
            let store = stores.first?["APFSPhysicalStore"] as? String ?? info["ParentWholeDisk"] as? String ?? ""
            let physical = store.replacingOccurrences(of: "s[0-9]+$", with: "", options: .regularExpression)
            let total = (info["APFSContainerSize"] as? NSNumber ?? info["TotalSize"] as? NSNumber)?.int64Value ?? 0
            let free = (info["APFSContainerFree"] as? NSNumber ?? info["FreeSpace"] as? NSNumber)?.int64Value ?? 0
            var volume = VolumeInfo(name: external ? (info["VolumeName"] as? String ?? URL(fileURLWithPath: path).lastPathComponent) : "Macintosh HD", path: path, total: total, free: free, external: external, physicalDisk: physical, connection: info["BusProtocol"] as? String ?? "未知", smart: info["SMARTStatus"] as? String ?? "Not Supported")
            volume.containerID = info["APFSContainerReference"] as? String
            return volume
        }
    }
}
