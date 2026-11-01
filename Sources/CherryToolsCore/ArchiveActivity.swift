import Foundation
import CNativeSensors

public struct ArchiveProgressSnapshot: Sendable {
    public var phase = "准备中"
    public var bytes: Int64 = 0
    public var total: Int64?
    public var items = 0
    public init() {}
}
public final class ArchiveProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ArchiveProgressSnapshot()
    private var lastUpdate = 0.0
    public init() {}
    public func update(phase: String, bytes: Int64 = 0, total: Int64? = nil, items: Int = 0, force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock(); defer { lock.unlock() }
        guard force || now - lastUpdate >= 0.15 || phase != value.phase else { return }
        value.phase = phase; value.bytes = bytes; value.total = total; value.items = items; lastUpdate = now
    }
    public func snapshot() -> ArchiveProgressSnapshot { lock.lock(); defer { lock.unlock() }; return value }
}
public enum ArchiveActivity {
    @TaskLocal public static var progress: ArchiveProgress?
}
/// Includes this host and its active external codecs. Limits are observed soft budgets.
public final class ArchiveResourceBudget: @unchecked Sendable {
    public static let shared = ArchiveResourceBudget()
    public static let memoryLimit: UInt64 = 768 * 1024 * 1024
    private let lock = NSLock()
    private var engines: Set<Int32> = []
    public func register(_ pid: Int32) { lock.lock(); engines.insert(pid); lock.unlock() }
    public func unregister(_ pid: Int32) { lock.lock(); engines.remove(pid); lock.unlock() }
    public func check() throws {
        lock.lock(); let pids = engines; lock.unlock()
        let total = pids.reduce(mc_physical_footprint()) { $0 + mc_process_footprint($1) }
        guard total <= Self.memoryLimit else { throw FinderToolError("归档组件与引擎合计超过 768 MiB 软预算，已停止当前任务，请分批处理。") }
    }
}
