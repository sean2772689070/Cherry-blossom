import Foundation
import Darwin
import CNativeSensors

/// Only records workspaces created by this process, never discovers by scanning
/// user folders. Final outputs are deliberately excluded from cleanup.
public enum ArchiveRecovery {
    public struct Record: Codable, Identifiable, Sendable {
        public let id: UUID
        public let path: String
        public let destination: String?
        public let pid: Int32
        public let device: Int32
        public let inode: UInt64
        public let created: Date
        public var processStarted: UInt64? = nil
    }
    public static var root: URL { CompanionSettings.fileURL.deletingLastPathComponent().appendingPathComponent("ArchiveWorkspaces") }
    private static func identity(_ path: String) -> stat? {
        var value = stat()
        guard lstat(path, &value) == 0, value.st_uid == getuid(), value.st_mode & S_IFMT != S_IFLNK else { return nil }
        return value
    }
    public static func track(_ workspace: URL, destination: URL? = nil, directory: URL = root) throws -> Record {
        guard let stamp = identity(workspace.path), allowedName(workspace.lastPathComponent) else { throw FinderToolError("无法记录归档临时输出，已停止任务。") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard directory.path == directory.resolvingSymlinksInPath().path else { throw FinderToolError("归档记录目录不能为链接。") }
        var record = Record(id: UUID(), path: workspace.path, destination: destination?.path, pid: getpid(), device: stamp.st_dev, inode: stamp.st_ino, created: Date())
        record.processStarted = mc_process_start_time(getpid())
        let file = directory.appendingPathComponent(record.id.uuidString + ".json")
        try JSONEncoder().encode(record).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return record
    }
    public static func finish(_ record: Record, directory: URL = root) {
        // An unsuccessful cleanup retains the record for the next launch.
        if !FileManager.default.fileExists(atPath: record.path) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(record.id.uuidString + ".json"))
        }
    }
    public static func pending(directory: URL = root) -> [Record] {
        guard directory.path == directory.resolvingSymlinksInPath().path,
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        return files.sorted { $0.lastPathComponent < $1.lastPathComponent }.prefix(500).compactMap { file in
            guard file.pathExtension == "json", let stamp = identity(file.path), stamp.st_size < 16384,
                  let data = try? Data(contentsOf: file), let record = try? JSONDecoder().decode(Record.self, from: data),
                  file.lastPathComponent == record.id.uuidString + ".json" else { return nil }
            if ownerMayBeRunning(record) { return nil }
            return record
        }
    }
    private static func ownerMayBeRunning(_ record: Record) -> Bool {
        guard record.pid > 0 else { return true }
        if kill(record.pid, 0) != 0 { return errno != ESRCH }
        if let started = record.processStarted, started != 0 {
            let current = mc_process_start_time(record.pid)
            if current != 0 { return current == started }
        }
        return true
    }
    private static func allowedName(_ name: String) -> Bool {
        for prefix in [".CherryArchive-", ".CherryExtract-", ".CherryCompress-", "CherryCodec-"] {
            if name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil { return true }
        }
        return false
    }
    public static func discard(_ record: Record, directory: URL = root) throws {
        guard !ownerMayBeRunning(record), Date().timeIntervalSince(record.created) > 60 else { throw FinderToolError("原任务仍可能运行，请稍后再核对。") }
        // A codec may outlive a force-killed agent. Never remove its workspace.
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-u", String(getuid()), "-f", "/Contents/Library/ArchiveCodec"]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        guard process.terminationStatus == 1 else { throw FinderToolError("仍有归档引擎运行，保留临时输出。") }
        let workspace = URL(fileURLWithPath: record.path).standardizedFileURL
        guard allowedName(workspace.lastPathComponent), workspace.path == workspace.resolvingSymlinksInPath().path,
              let stamp = identity(workspace.path), stamp.st_dev == record.device, stamp.st_ino == record.inode else {
            if !FileManager.default.fileExists(atPath: record.path) { finish(record, directory: directory); return }
            throw FinderToolError("临时输出身份或路径已变化，保留供人工核对。")
        }
        try FileManager.default.trashItem(at: workspace, resultingItemURL: nil)
        finish(record, directory: directory)
    }
}
