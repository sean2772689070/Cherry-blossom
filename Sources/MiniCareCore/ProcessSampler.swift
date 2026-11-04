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
    /// Classification belongs to the sample. Resolving links during SwiftUI body
    /// evaluation repeatedly performs filesystem I/O on the main thread.
    public let isUserApplication: Bool

    init(name: String, path: String, footprint: UInt64, cpu: Double? = nil, count: Int, pids: [Int32], isUserApplication: Bool? = nil) {
        self.name = name; self.path = path; self.footprint = footprint; self.cpu = cpu; self.count = count; self.pids = pids
        self.isUserApplication = isUserApplication ?? Self.classifyApplication(path)
    }

    static func classifyApplication(_ path: String) -> Bool {
        guard path.hasSuffix(".app") else { return false }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        return !["/System/", "/usr/", "/bin/", "/sbin/", "/Library/Apple/", "/Library/CoreServices/"].contains { resolved.hasPrefix($0) }
            && resolved != "/Applications/Safari.app"
    }
}

public struct ProcessSnapshot: Sendable {
    public let groups: [ProcessGroup]
    public let readable: Int
    public let unreadable: Int
    public let sampledAt: Date
    public var truncated = false
    public var applications: [ProcessGroup] { groups.filter(\.isUserApplication) }
}

/// Never invoked by the resident monitor. A window or quick panel owns its lifetime.
public actor ProcessSampler {
    private struct Identity {
        let started: UInt64
        let path: String
        let title: String
        let isUserApplication: Bool
        let sampled: TimeInterval
    }
    typealias SampleReader = @Sendable (inout [MCProcessSample], inout Int32, inout Int32) -> Int32
    typealias IdentityReader = @Sendable (Int32) -> (name: String, path: String)
    private let readSamples: SampleReader
    private let readIdentity: IdentityReader
    private let clock: @Sendable () -> TimeInterval
    private var previous: [Int32: (UInt64, Double)] = [:]
    private var previousTime: TimeInterval?
    private var buffer: [MCProcessSample] = []
    private var identities: [Int32: Identity] = [:]
    private var previousGroupCount = 0
    public func reset() { previous = [:]; previousTime = nil; identities = [:]; buffer = []; previousGroupCount = 0 }
    public init() {
        readSamples = { buffer, unreadable, total in mc_process_samples(&buffer, Int32(buffer.count), &unreadable, &total) }
        readIdentity = { pid in
            var name = [CChar](repeating: 0, count: 128), path = [CChar](repeating: 0, count: 4096)
            mc_process_identity(pid, &name, Int32(name.count), &path, Int32(path.count))
            return (name.withUnsafeBytes { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) },
                    path.withUnsafeBytes { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) })
        }
        clock = { ProcessInfo.processInfo.systemUptime }
    }
    init(readSamples: @escaping SampleReader, readIdentity: @escaping IdentityReader, clock: @escaping @Sendable () -> TimeInterval) {
        self.readSamples = readSamples; self.readIdentity = readIdentity; self.clock = clock
    }
    public func sample() -> ProcessSnapshot {
        if buffer.isEmpty { buffer = Array(repeating: MCProcessSample(), count: 256) }
        var unreadable: Int32 = 0, total: Int32 = 0
        var available = readSamples(&buffer, &unreadable, &total)
        if available > buffer.count, buffer.count < 16384 {
            buffer = Array(repeating: MCProcessSample(), count: min(16384, Int(available) + 128))
            available = readSamples(&buffer, &unreadable, &total)
        }
        let count = min(Int(available), buffer.count)
        let now = clock()
        guard count >= 0 else {
            previous.removeAll(keepingCapacity: true); previousTime = nil
            return ProcessSnapshot(groups: [], readable: 0, unreadable: Int(unreadable), sampledAt: Date())
        }
        let elapsed = previousTime.map { max(0.1, now - $0) }
        var next: [Int32: (UInt64, Double)] = [:], groups: [String: ProcessGroup] = [:]
        var nextIdentities: [Int32: Identity] = [:]
        next.reserveCapacity(count); nextIdentities.reserveCapacity(count); groups.reserveCapacity(min(count, previousGroupCount))
        var classifications: [String: Bool] = [:]
        for index in 0..<count {
            let value = buffer[index]
            let identity: Identity
            if let cached = identities[value.pid], cached.started == value.started, now - cached.sampled < 30 { identity = cached }
            else {
                let resolved = readIdentity(value.pid)
                let path: String, title: String
                if let boundary = resolved.path.range(of: ".app/") {
                    path = String(resolved.path[..<boundary.lowerBound]) + ".app"
                    title = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                } else {
                    path = resolved.path.isEmpty ? "pid:\(value.pid)" : resolved.path
                    title = resolved.name.isEmpty ? "进程 \(value.pid)" : resolved.name
                }
                let application = classifications[path] ?? ProcessGroup.classifyApplication(path)
                classifications[path] = application
                identity = Identity(started: value.started, path: path, title: title, isUserApplication: application, sampled: now)
            }
            nextIdentities[value.pid] = identity
            next[value.pid] = (value.started, value.cpu_seconds)
            let old = previous[value.pid]
            let cpu = elapsed.flatMap { interval in old.flatMap { $0.0 == value.started && value.cpu_seconds >= $0.1 ? (value.cpu_seconds - $0.1) / interval * 100 : nil } }
            if groups[identity.path] == nil {
                groups[identity.path] = ProcessGroup(name: identity.title, path: identity.path, footprint: 0, count: 0, pids: [], isUserApplication: identity.isUserApplication)
            }
            // Mutate the dictionary value in place. Copying it out before append
            // copies the entire PID array for each helper of a large application.
            groups[identity.path]!.footprint += value.footprint
            if let cpu { groups[identity.path]!.cpu = (groups[identity.path]!.cpu ?? 0) + cpu }
            groups[identity.path]!.count += 1
            groups[identity.path]!.pids.append(value.pid)
        }
        previous = next; previousTime = now; identities = nextIdentities; previousGroupCount = groups.count
        return ProcessSnapshot(groups: groups.values.sorted { $0.footprint == $1.footprint ? $0.id < $1.id : $0.footprint > $1.footprint }, readable: count, unreadable: Int(unreadable), sampledAt: Date(), truncated: available > buffer.count || total >= 65536)
    }
}
