import Foundation
import CNativeSensors

public struct ProcessGroup: Identifiable, Sendable {
    public var id: String { path.isEmpty ? name : path }
    public let name: String
    public let path: String
    public var footprint: UInt64
    public var cpu: Double?
    public var count: Int
    public var pids: [Int32]
    public var canTerminate: Bool { path.hasSuffix(".app") }
}

public struct ProcessSnapshot: Sendable {
    public let groups: [ProcessGroup]
    public let readable: Int
    public let unreadable: Int
    public let sampledAt: Date
    public var truncated = false
}

/// Never invoked by the resident monitor. A window or quick panel owns its lifetime.
public actor ProcessSampler {
    private var previous: [Int32: (UInt64, Double)] = [:]
    private var previousTime: TimeInterval?
    private var buffer: [MCProcessSample] = []
    private var identities: [Int32: (UInt64, String, String, TimeInterval)] = [:]
    public func reset() { previous = [:]; previousTime = nil; identities = [:]; buffer = [] }
    public init() {}
    public func sample() -> ProcessSnapshot {
        if buffer.isEmpty { buffer = Array(repeating: MCProcessSample(), count: 256) }
        var unreadable: Int32 = 0, total: Int32 = 0
        var available = mc_process_samples(&buffer, Int32(buffer.count), &unreadable, &total)
        if available > buffer.count, buffer.count < 16384 {
            buffer = Array(repeating: MCProcessSample(), count: min(16384, Int(available) + 128))
            available = mc_process_samples(&buffer, Int32(buffer.count), &unreadable, &total)
        }
        let count = min(Int(available), buffer.count)
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = previousTime.map { max(0.1, now - $0) }
        var next: [Int32: (UInt64, Double)] = [:], groups: [String: ProcessGroup] = [:]
        guard count >= 0 else { return ProcessSnapshot(groups: [], readable: 0, unreadable: Int(unreadable), sampledAt: Date()) }
        var nextIdentities: [Int32: (UInt64, String, String, TimeInterval)] = [:]
        for index in 0..<count {
            let value = buffer[index]
            let identity: (UInt64, String, String, TimeInterval)
            if let cached = identities[value.pid], cached.0 == value.started, now - cached.3 < 30 { identity = cached }
            else {
                var name = [CChar](repeating: 0, count: 128), path = [CChar](repeating: 0, count: 4096)
                mc_process_identity(value.pid, &name, Int32(name.count), &path, Int32(path.count))
                identity = (value.started, String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self), String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self), now)
            }
            nextIdentities[value.pid] = identity
            let name = identity.1, path = identity.2
            next[value.pid] = (value.started, value.cpu_seconds)
            let old = previous[value.pid]
            let cpu = elapsed.flatMap { interval in old.flatMap { $0.0 == value.started && value.cpu_seconds >= $0.1 ? (value.cpu_seconds - $0.1) / interval * 100 : nil } }
            let appPath: String
            let title: String
            if let boundary = path.range(of: ".app/") {
                appPath = String(path[..<boundary.lowerBound]) + ".app"
                title = URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent
            } else {
                appPath = path.isEmpty ? "pid:\(value.pid)" : path
                title = name.isEmpty ? "进程 \(value.pid)" : name
            }
            if var group = groups[appPath] {
                group.footprint += value.footprint
                if let cpu { group.cpu = (group.cpu ?? 0) + cpu }
                group.count += 1; group.pids.append(value.pid); groups[appPath] = group
            } else { groups[appPath] = ProcessGroup(name: title, path: appPath, footprint: value.footprint, cpu: cpu, count: 1, pids: [value.pid]) }
        }
        previous = next; previousTime = now; identities = nextIdentities
        return ProcessSnapshot(groups: groups.values.sorted { $0.footprint > $1.footprint }, readable: Int(count), unreadable: Int(unreadable), sampledAt: Date(), truncated: available > buffer.count || total >= 65536)
    }
}
