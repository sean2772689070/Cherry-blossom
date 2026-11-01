import Foundation
import Darwin
import MiniCareCore

struct JunkPendingRecord: Codable, Identifiable, Sendable {
    let id: UUID
    let originalPath: String
    let stageDirectory: String
    let identity: JunkFileIdentity
    let created: Date
    let pid: Int32
    var processStarted: UInt64?
    var phase = "prepared"
    var trashPath: String?
}
enum JunkPendingStore {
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
    static func restore(_ record: JunkPendingRecord, environment: JunkEnvironment = .init(), directory: URL = root) throws {
        guard record.pid != getpid() || Date().timeIntervalSince(record.created) > 2 else { throw AnalysisError("原任务仍可能运行，请先等待。") }
        if record.pid != getpid(), kill(record.pid, 0) == 0 {
            let current = JunkActivityReader.startTime(record.pid)
            guard let started = record.processStarted, current != 0, current != started else { throw AnalysisError("原任务仍可能运行，暂存文件保留。") }
        }
        let original = URL(fileURLWithPath: record.originalPath)
        let stage = URL(fileURLWithPath: record.stageDirectory)
        guard stage.lastPathComponent == ".CherryJunk-" + record.id.uuidString,
              stage.deletingLastPathComponent() == original.deletingLastPathComponent(),
              SafeJunkPolicy.recognizes(original, environment: environment),
              SafeJunkPolicy.isPhysicalPath(stage) else { throw AnalysisError("恢复路径不在规则范围内，保留供人工核对。") }
        let file = stage.appendingPathComponent(original.lastPathComponent)
        if let current = JunkFileIdentity(at: original), record.identity.sameContent(current), JunkFileIdentity(at: file) == nil {
            try finish(record, directory: directory); _ = rmdir(stage.path); return
        }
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
