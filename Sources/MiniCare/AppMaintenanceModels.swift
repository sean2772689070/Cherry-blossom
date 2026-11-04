import Foundation
import Darwin
import MiniCareCore

/// Captured on discovery and checked again immediately before a destructive step.
/// Directory contents may be large; identity checks never hash a whole application.
struct MaintenanceIdentity: Codable, Sendable, Equatable {
    let device: Int32
    let inode: UInt64
    let mode: UInt16
    let bytes: Int64
    let seconds: Int64
    let nanos: Int64
    init?(_ url: URL) {
        var value = stat()
        guard lstat(url.path, &value) == 0 else { return nil }
        device = value.st_dev; inode = value.st_ino; mode = value.st_mode
        bytes = value.st_size; seconds = Int64(value.st_mtimespec.tv_sec); nanos = Int64(value.st_mtimespec.tv_nsec)
    }
    var isLink: Bool { mode & S_IFMT == S_IFLNK }
    func sameObject(as other: MaintenanceIdentity?) -> Bool {
        guard let other else { return false }
        return device == other.device && inode == other.inode && mode & S_IFMT == other.mode & S_IFMT
    }
}

struct MaintenanceIssue: Identifiable, Sendable {
    var id: String { path + message }
    let path: String
    let message: String
}

enum MaintenanceKind: String, Codable, Sendable {
    case file = "用户文件", application = "应用本体", cache = "缓存", preference = "设置", support = "应用数据", container = "沙盒容器", group = "共享容器", agent = "启动代理", service = "系统组件", link = "迁移链接", orphan = "疑似残留", installer = "安装包"
}

struct MaintenanceEntry: Identifiable, Sendable {
    var id: String { url.path }
    let url: URL
    let kind: MaintenanceKind
    let bytes: Int64
    let identity: MaintenanceIdentity
    let evidence: String
    var defaultSelected: Bool
    var blocked: String?
    let agentLabel: String?
    let originalLinkTarget: String?
    var ownerID: String? = nil
    var name: String { url.lastPathComponent }
}

struct AppFingerprint: Codable, Sendable {
    let name: String
    let bundleID: String
    let path: String
    let identity: MaintenanceIdentity
    init?(_ app: InstalledApp) {
        guard let value = MaintenanceIdentity(app.url) else { return nil }
        name = app.name; bundleID = app.bundleID; path = app.url.path; identity = value
    }
    var installed: InstalledApp { InstalledApp(name: name, bundleID: bundleID, version: "", url: URL(fileURLWithPath: path)) }
}

struct MaintenancePlan: Identifiable, Sendable {
    let id = UUID()
    let title: String
    let app: AppFingerprint?
    var entries: [MaintenanceEntry]
    var issues: [MaintenanceIssue] = []
    var cancelled = false
    var sourceRoots: [URL] = []
    var readableSummary: String {
        "\(entries.count) 项 · \(Format.bytes(entries.reduce(0) { $0 + $1.bytes }))"
    }
}

struct MaintenanceScan: Sendable {
    var entries: [MaintenanceEntry] = []
    var issues: [MaintenanceIssue] = []
    var visited = 0
    var limited = false
    var cancelled = false
}

enum MaintenanceState: String, Codable, Sendable {
    case running, completed, partial, restoring, restored
    case partialRestore = "partial_restore"
    var title: String {
        switch self {
        case .running: "处理中"
        case .completed: "处理完成"
        case .partial: "部分完成"
        case .restoring: "恢复待核对"
        case .restored: "全部恢复"
        case .partialRestore: "部分恢复"
        }
    }
}

struct RemovalReceipt: Identifiable, Codable, Sendable {
    let id: UUID
    let date: Date
    let title: String
    let appID: String?
    var files: [TrashedEntry]
    var failures: [String]
    var remaining: [String]
    var notes: [String]
    var state: MaintenanceState? = nil
    var pendingPath: String? = nil
    var plannedPaths: [String]? = nil
    var estimatedBytes: Int64? = nil
    var totalFiles: Int? = nil
    var totalRestored: Int? = nil
    var totalRecoverable: Int? = nil
    var isSummary: Bool { totalFiles != nil }
    var movedCount: Int { totalFiles ?? files.count }
    var interrupted: Bool { state == .running || state == .restoring }
    var restoredCount: Int { totalRestored ?? files.filter { $0.restored }.count }
    var recoverableCount: Int { totalRecoverable ?? files.filter { !$0.restored && $0.trashPath != nil }.count }
}

struct TrashedEntry: Identifiable, Codable, Sendable {
    var id: String { originalPath }
    let originalPath: String
    var trashPath: String?
    let identity: MaintenanceIdentity
    let kind: MaintenanceKind
    let agentLabel: String?
    var restored = false
}

struct DuplicateAppGroup: Identifiable, Sendable {
    var id: String { bundleID }
    let bundleID: String
    let apps: [InstalledApp]
}
