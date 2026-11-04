import Foundation
import Darwin
import MiniCareCore

enum JunkPendingPhase: String, Codable, Sendable { case prepared, staged, trashed }
struct JunkPendingRecord: Codable, Identifiable, Sendable {
    let id: UUID
    let originalPath: String
    let stageDirectory: String
    let identity: JunkFileIdentity
    let created: Date
    let pid: Int32
    var processStarted: UInt64?
    var phase: JunkPendingPhase = .prepared
    var trashPath: String?
    var receiptID: UUID?
}
enum JunkPendingStore {
    private final class ActiveRecords: @unchecked Sendable {
        let lock = NSLock()
        var ids = Set<UUID>()
    }
    private static let active = ActiveRecords()
    static func begin(_ id: UUID) { active.lock.withLock { _ = active.ids.insert(id) } }
    static func end(_ id: UUID) { active.lock.withLock { _ = active.ids.remove(id) } }
    static var root: URL { MaintenanceHistory.root.deletingLastPathComponent().appendingPathComponent("JunkPending") }
    static func save(_ record: JunkPendingRecord, directory: URL = root) throws {
        try MaintenanceHistory.ensureRoot(directory)
        let url = directory.appendingPathComponent(record.id.uuidString + ".json")
        let data = try JSONEncoder().encode(record)
        guard data.count <= 32768 else { throw AnalysisError("中断恢复记录超出上限，未开始移动。") }
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw AnalysisError("恢复意图无法持久化，未开始移动。") }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw AnalysisError("恢复意图写入失败，未开始移动。") }
    }
    static func finish(_ record: JunkPendingRecord, directory: URL = root) throws {
        try MaintenanceHistory.ensureRoot(directory)
        guard unlink(directory.appendingPathComponent(record.id.uuidString + ".json").path) == 0 || errno == ENOENT else { throw AnalysisError("恢复记录未能移除，保留记录供再次核对。") }
    }
    static func records(directory: URL = root) throws -> [JunkPendingRecord] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        try MaintenanceHistory.ensureRoot(directory)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        guard files.count <= 1000 else { throw AnalysisError("中断记录过多，请先核对恢复目录；没有自动清除记录。") }
        return try files.filter { $0.pathExtension == "json" }.map { url in
            let record = try JSONDecoder().decode(JunkPendingRecord.self, from: ConfigurationFile.read(url, limit: 32768))
            guard url.lastPathComponent == record.id.uuidString + ".json" else { throw AnalysisError("中断记录标识异常，原文件保留。") }
            return record
        }.sorted { $0.created > $1.created }
    }
    private static func requireStopped(_ record: JunkPendingRecord) throws {
        guard !active.lock.withLock({ active.ids.contains(record.id) }) else { throw AnalysisError("原任务仍在运行，请先等待。") }
        guard record.pid != getpid() || Date().timeIntervalSince(record.created) > 2 else { throw AnalysisError("原任务仍可能运行，请先等待。") }
        if record.pid != getpid(), kill(record.pid, 0) == 0 {
            let current = JunkActivityReader.startTime(record.pid)
            guard let started = record.processStarted, current != 0, current != started else { throw AnalysisError("原任务仍可能运行，暂存文件保留。") }
        } else if record.pid != getpid(), errno != ESRCH {
            throw AnalysisError("无法确认原任务已停止，暂存文件保留。")
        }
    }
    /// Reconcile only durable, identity-matching trash receipts; never search user folders.
    static func reconcileCompleted(environment: JunkEnvironment = .init(), directory: URL = root, historyDirectory: URL = MaintenanceHistory.root,
                                   isTrash: (URL) -> Bool = MaintenanceHistory.isTrash) throws -> [JunkPendingRecord] {
        try records(directory: directory).filter { record in
            do {
                try requireStopped(record)
                let stage = URL(fileURLWithPath: record.stageDirectory)
                guard validShape(record, environment: environment), JunkFileIdentity(at: stage.appendingPathComponent(URL(fileURLWithPath: record.originalPath).lastPathComponent)) == nil,
                      let (_, entry) = try trashReceipt(record, historyDirectory: historyDirectory),
                      let trashPath = entry.trashPath, isTrash(URL(fileURLWithPath: trashPath)),
                      let actual = JunkFileIdentity(at: URL(fileURLWithPath: trashPath)), record.identity.sameContent(actual) else { return true }
                try finish(record, directory: directory)
                if SafeJunkPolicy.isPhysicalPath(stage) { _ = rmdir(stage.path) }
                return false
            } catch { return true }
        }
    }
    private static func validShape(_ record: JunkPendingRecord, environment: JunkEnvironment) -> Bool {
        let original = URL(fileURLWithPath: record.originalPath), stage = URL(fileURLWithPath: record.stageDirectory)
        return stage.lastPathComponent == ".CherryJunk-" + record.id.uuidString && stage.deletingLastPathComponent() == original.deletingLastPathComponent() &&
            SafeJunkPolicy.recognizes(original, environment: environment) && SafeJunkPolicy.isPhysicalPath(original.deletingLastPathComponent())
    }
    private static func trashReceipt(_ record: JunkPendingRecord, historyDirectory: URL) throws -> (RemovalReceipt, TrashedEntry)? {
        // New records address their receipt directly; older records use a bounded time window.
        var receipts: [RemovalReceipt] = []
        if let id = record.receiptID {
            if let receipt = try MaintenanceHistory.detail(id, directory: historyDirectory, limit: 0) { receipts = [receipt] }
        } else {
            for offset in stride(from: 0, to: 600, by: 30) {
                let page = try MaintenanceHistory.summaries(directory: historyDirectory, offset: offset)
                receipts += page.filter { abs($0.date.timeIntervalSince(record.created)) <= 3600 }
                if page.count < 30 || page.last.map({ $0.date < record.created.addingTimeInterval(-3600) }) == true { break }
            }
        }
        for receipt in receipts {
            for offset in stride(from: 0, to: receipt.movedCount, by: 200) {
                let page = try ReceiptDatabase.shared.entries(receipt.id, directory: historyDirectory, offset: offset)
                if let entry = page.map(\.1).first(where: { $0.originalPath == record.originalPath && !$0.restored && $0.identity.device == record.identity.device && $0.identity.inode == record.identity.inode }) { return (receipt, entry) }
            }
        }
        return nil
    }
    static func restore(_ record: JunkPendingRecord, environment: JunkEnvironment = .init(), directory: URL = root, historyDirectory: URL = MaintenanceHistory.root) throws {
        try requireStopped(record)
        let original = URL(fileURLWithPath: record.originalPath)
        let stage = URL(fileURLWithPath: record.stageDirectory)
        guard validShape(record, environment: environment) else { throw AnalysisError("恢复路径不在规则范围内，保留供人工核对。") }
        let file = stage.appendingPathComponent(original.lastPathComponent)
        if JunkFileIdentity(at: file) == nil, let (receipt, entry) = try trashReceipt(record, historyDirectory: historyDirectory) {
            _ = try MaintenanceHistory.restore(receipt, directory: historyDirectory, selectedPaths: [entry.originalPath])
            guard let current = JunkFileIdentity(at: original), record.identity.sameContent(current) else { throw AnalysisError("废纸篓恢复尚未完成，请从操作记录核对。") }
            try finish(record, directory: directory); _ = rmdir(stage.path); return
        }
        if let current = JunkFileIdentity(at: original), record.identity.sameContent(current), JunkFileIdentity(at: file) == nil {
            try finish(record, directory: directory); _ = rmdir(stage.path); return
        }
        guard SafeJunkPolicy.isPhysicalPath(stage) else { throw AnalysisError("暂存目录不可访问或已变化，保留记录供核对。") }
        guard let current = JunkFileIdentity(at: file), record.identity.sameContent(current), JunkFileIdentity(at: original) == nil else { throw AnalysisError("原位置冲突或暂存内容变化，没有覆盖任何文件，请先在访达核对。") }
        let parentFD = open(original.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parentFD >= 0 else { throw AnalysisError("原目录无法安全打开。") }; defer { close(parentFD) }
        let stageFD = openat(parentFD, stage.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard stageFD >= 0 else { throw AnalysisError("暂存目录无法安全打开。") }; defer { close(stageFD) }
        guard renameatx_np(stageFD, original.lastPathComponent, parentFD, original.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else { throw AnalysisError("恢复失败或出现同名文件，暂存原件已保留。") }
        _ = unlinkat(parentFD, stage.lastPathComponent, AT_REMOVEDIR)
        try finish(record, directory: directory)
    }
}
