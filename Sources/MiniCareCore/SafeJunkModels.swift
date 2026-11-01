import Foundation
import Darwin

public enum JunkCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case browser = "浏览器缓存", developer = "开发工具缓存", diagnostics = "过期诊断报告"
    public var id: String { rawValue }
}
public struct JunkFileIdentity: Codable, Equatable, Sendable {
    public let device: Int32
    public let inode: UInt64
    public let mode: UInt16
    public let owner: UInt32
    public let links: UInt16
    public let bytes: Int64
    public let modified: Int64
    public let modifiedNanos: Int64
    public let changed: Int64
    public let changedNanos: Int64
    public let accessed: Int64
    public let accessedNanos: Int64
    public init(_ value: stat) {
        device = value.st_dev; inode = value.st_ino; mode = value.st_mode; owner = value.st_uid; links = value.st_nlink; bytes = value.st_size
        modified = Int64(value.st_mtimespec.tv_sec); modifiedNanos = Int64(value.st_mtimespec.tv_nsec)
        changed = Int64(value.st_ctimespec.tv_sec); changedNanos = Int64(value.st_ctimespec.tv_nsec)
        accessed = Int64(value.st_atimespec.tv_sec); accessedNanos = Int64(value.st_atimespec.tv_nsec)
    }
    public init?(at url: URL) { var value = stat(); guard lstat(url.path, &value) == 0 else { return nil }; self.init(value) }
    public var regular: Bool { mode & S_IFMT == S_IFREG }
    public var directory: Bool { mode & S_IFMT == S_IFDIR }
    public var lastUse: Date { Date(timeIntervalSince1970: Double(max(modified, accessed))) }
    public func sameObject(_ other: Self) -> Bool { device == other.device && inode == other.inode && owner == other.owner && mode & S_IFMT == other.mode & S_IFMT }
    public func sameContent(_ other: Self) -> Bool { sameObject(other) && mode == other.mode && links == other.links && bytes == other.bytes && modified == other.modified && modifiedNanos == other.modifiedNanos }
}
public struct JunkEnvironment: Sendable {
    public let home: URL
    public let uid: UInt32
    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, uid: UInt32 = getuid()) { self.home = home; self.uid = uid }
}
public struct JunkCandidate: Identifiable, Sendable {
    public var id: String { url.path }
    public let url: URL
    public let ruleID: String
    public let title: String
    public let category: JunkCategory
    public let reason: String
    public let impact: String
    public let identity: JunkFileIdentity
    public let rootIdentity: JunkFileIdentity
    public let originalLastUse: Date
    public let allocatedBytes: Int64
    public let minimumDays: Int
    public let ownerBundleIDs: Set<String>
    public let ownerProcessNames: Set<String>
    public let blocked: String?
}
public struct JunkScanResult: Sendable {
    public var id = UUID()
    public var created = Date()
    public var candidates: [JunkCandidate] = []
    public var visited = 0
    public var protected = 0
    public var skipped = 0
    public var cancelled = false
    public var limited = false
    public var issues: [String] = []
    public var policyVersion = SafeJunkPolicy.version
    public var bytes: Int64 { candidates.reduce(0) { $0 + $1.allocatedBytes } }
    public init() {}
}
public struct JunkActivity: Sendable {
    public var bundleIDs: Set<String>
    public var processNames: Set<String>
    public var reliable: Bool
    public init(bundleIDs: Set<String> = [], processNames: Set<String> = [], reliable: Bool = true) { self.bundleIDs = bundleIDs; self.processNames = processNames; self.reliable = reliable }
    public func blocks(_ candidate: JunkCandidate) -> Bool { !reliable || !bundleIDs.isDisjoint(with: candidate.ownerBundleIDs) || processNames.contains(where: { process in candidate.ownerProcessNames.contains { process == $0 || process.hasPrefix($0 + " ") } }) }
}
public struct JunkProtectionSettings: Codable, Sendable {
    public var schema = 1
    public var paths: [String] = []
    public init() {}
    enum CodingKeys: String, CodingKey { case schema, paths }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schema = try values.decodeIfPresent(Int.self, forKey: .schema) ?? 1
        paths = try values.decodeIfPresent([String].self, forKey: .paths) ?? []
        guard schema == 1, paths.count <= 256, paths.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") && $0.utf8.count <= 4096 }) else { throw JunkSafetyError("保护名单无效，已停止垃圾清理。") }
    }
    public static var file: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MiniCare/junk-protection.json") }
    public static func load(at url: URL = file) throws -> Self {
        let result = ConfigurationFile.load(Self.self, at: url)
        if let value = result.value { return value }
        if FileManager.default.fileExists(atPath: url.appendingPathExtension("last-good").path) {
            return try JSONDecoder().decode(Self.self, from: ConfigurationFile.read(url.appendingPathExtension("last-good")))
        }
        guard result.issue == nil else { throw JunkSafetyError("保护名单无法读取，已停止扫描和清理，请修复名单后重试。") }
        return Self()
    }
    public func save(at url: URL = file) throws {
        let data = try JSONEncoder().encode(self); _ = try JSONDecoder().decode(Self.self, from: data)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try ConfigurationFile.write(data, to: url)
    }
    public func protects(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return paths.contains { original in
            let root = URL(fileURLWithPath: original).standardizedFileURL.path
            return root == "/" || path == root || path.hasPrefix(root + "/")
        }
    }
}
public struct JunkSafetyError: LocalizedError, Sendable {
    public let text: String
    public init(_ text: String) { self.text = text }
    public var errorDescription: String? { text }
}
