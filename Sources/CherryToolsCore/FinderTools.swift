import Foundation
import CryptoKit
import Darwin

public struct FinderFileType: Codable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var fileExtension: String
    public var templatePath: String?
    public var openAppPath: String?
    public init(id: String, name: String, fileExtension: String, templatePath: String? = nil, openAppPath: String? = nil) {
        self.id = id; self.name = name; self.fileExtension = fileExtension; self.templatePath = templatePath; self.openAppPath = openAppPath
    }
}
public struct FinderOpenApp: Codable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var path: String
    public var arguments: [String]
    public var environment: [String: String]
    public var newInstance: Bool
    public init(id: String, name: String, path: String, arguments: [String] = [], environment: [String: String] = [:], newInstance: Bool = false) {
        self.id = id; self.name = name; self.path = path; self.arguments = arguments; self.environment = environment; self.newInstance = newInstance
    }
}
public struct FinderDirectory: Codable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var path: String
    public init(id: String, name: String, path: String) { self.id = id; self.name = name; self.path = path }
}
public struct FinderMenuNode: Codable, Sendable {
    public var id: String?
    public var itemType: String?
    public var type: String
    public var title: String?
    public var icon: String?
    public var children: [FinderMenuNode]?
    public init(id: String? = nil, itemType: String? = nil, type: String, title: String? = nil, icon: String? = nil, children: [FinderMenuNode]? = nil) {
        self.id = id; self.itemType = itemType; self.type = type; self.title = title; self.icon = icon; self.children = children
    }
}
public struct FinderToolsConfiguration: Codable, Sendable {
    public var schema = 1
    public var revision = "legacy"
    public var enabled = false
    public var fileTypes: [FinderFileType] = []
    public var applications: [FinderOpenApp] = []
    public var directories: [FinderDirectory] = []
    public var actions: [String] = ["copy-path", "delete-direct", "hide", "unhide"]
    public var menu: [FinderMenuNode] = []
    public var monitoredPaths: [String] = [FileManager.default.homeDirectoryForCurrentUser.path, "/Volumes"]
    public init() {}
    enum CodingKeys: String, CodingKey { case schema, revision, enabled, fileTypes, applications, directories, actions, menu, monitoredPaths }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decodeIfPresent(Int.self, forKey: .schema) ?? 1
        revision = try c.decodeIfPresent(String.self, forKey: .revision) ?? "legacy"
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        fileTypes = try c.decodeIfPresent([FinderFileType].self, forKey: .fileTypes) ?? []
        applications = try c.decodeIfPresent([FinderOpenApp].self, forKey: .applications) ?? []
        directories = try c.decodeIfPresent([FinderDirectory].self, forKey: .directories) ?? []
        actions = try c.decodeIfPresent([String].self, forKey: .actions) ?? ["copy-path", "delete-direct", "hide", "unhide"]
        menu = try c.decodeIfPresent([FinderMenuNode].self, forKey: .menu) ?? []
        monitoredPaths = try c.decodeIfPresent([String].self, forKey: .monitoredPaths) ?? [FileManager.default.homeDirectoryForCurrentUser.path, "/Volumes"]
        guard schema == 1, fileTypes.count <= 128, applications.count <= 128, directories.count <= 128, actions.count <= 64, monitoredPaths.count <= 128,
              Set(fileTypes.map(\.id)).count == fileTypes.count, Set(applications.map(\.id)).count == applications.count, Set(directories.map(\.id)).count == directories.count else {
            throw DecodingError.dataCorruptedError(forKey: .schema, in: c, debugDescription: "Invalid Finder configuration or unsupported version")
        }
        var count = 0
        func validate(_ nodes: [FinderMenuNode], depth: Int) -> Bool {
            guard depth <= 8 else { return false }
            for node in nodes { count += 1; if count > 512 || !validate(node.children ?? [], depth: depth + 1) { return false } }
            return true
        }
        guard validate(menu, depth: 0) else { throw DecodingError.dataCorruptedError(forKey: .menu, in: c, debugDescription: "Finder menu exceeds limit") }
    }
    public static var fileURL: URL {
        // The extension's Foundation home points inside its sandbox container.
        // Resolve the account home explicitly; the extension has a narrowly
        // scoped read-only entitlement for this one configuration directory.
        let path = getpwuid(getuid()).flatMap { $0.pointee.pw_dir }.map { String(cString: $0) } ?? FileManager.default.homeDirectoryForCurrentUser.path
        return URL(fileURLWithPath: path).appendingPathComponent("Library/Application Support/MiniCare/Tools/finder.json")
    }
    public static func load() -> Self {
        ToolConfigurationFile.load(Self.self, at: fileURL).value ?? Self()
    }
    public func save() throws {
        let directory = Self.fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var value = self; value.revision = UUID().uuidString
        let data = try JSONEncoder().encode(value); _ = try JSONDecoder().decode(Self.self, from: data)
        try ToolConfigurationFile.write(data, to: Self.fileURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.fileURL.path)
    }
}
public struct FinderToolError: Error, LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
public enum FinderFileOperations {
    public static func createUntitled(in directory: URL, type: FinderFileType, bundledTemplates: URL) throws -> URL {
        let ext = type.fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        for number in 0..<10000 {
            let name = number == 0 ? "未命名" : "未命名 \(number + 1)"
            let candidate = directory.appendingPathComponent(name + "." + ext)
            if FileManager.default.fileExists(atPath: candidate.path) { continue }
            do { return try create(in: directory, type: type, proposedName: name, bundledTemplates: bundledTemplates) }
            catch { if FileManager.default.fileExists(atPath: candidate.path) { continue }; throw error }
        }
        throw FinderToolError("未命名文件过多，请先整理当前文件夹。")
    }
    public static func validateFolder(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              FileManager.default.isWritableFile(atPath: url.path) else { throw FinderToolError("这个文件夹不可写，或位置已变化。") }
    }
    public static func create(in directory: URL, type: FinderFileType, proposedName: String, bundledTemplates: URL) throws -> URL {
        try validateFolder(directory)
        let raw = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, ![".", ".."].contains(raw), !raw.contains("/"), !raw.contains(":"), !raw.contains("\0") else { throw FinderToolError("请输入有效文件名，不能包含斜杠、冒号或空字符。") }
        let ext = type.fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        guard !ext.isEmpty, ext.range(of: #"^[a-z0-9]{1,12}$"#, options: .regularExpression) != nil else { throw FinderToolError("文件类型无效。") }
        let name = raw.lowercased().hasSuffix("." + ext) ? raw : raw + "." + ext
        let target = directory.appendingPathComponent(name)
        let descriptor = open(target.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o644)
        guard descriptor >= 0 else { throw FinderToolError(errno == EEXIST ? "此处已有同名文件，请更换名称。" : "无法创建文件，请检查文件夹权限。") }
        var success = false
        defer { close(descriptor); if !success { unlink(target.path) } }
        let source: URL?
        if let path = type.templatePath, !path.isEmpty { source = URL(fileURLWithPath: path) }
        else if ["txt", "md", "json"].contains(ext) { source = nil }
        else { source = bundledTemplates.appendingPathComponent("Blank." + ext) }
        if let source {
            var info = stat()
            guard lstat(source.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size < 32_000_000 else { throw FinderToolError("缺少有效的 \(type.name) 模板；没有创建空壳文件。请在工具设置选择可正常打开的模板。") }
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            while let data = try input.read(upToCount: 65536), !data.isEmpty { try write(data, descriptor: descriptor) }
        } else { try write(Data((ext == "json" ? "{}\n" : "").utf8), descriptor: descriptor) }
        guard fsync(descriptor) == 0 else { throw FinderToolError("文件保存未完成，请检查磁盘剩余空间。") }
        success = true; return target
    }
    private static func write(_ data: Data, descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                guard count > 0 else { throw FinderToolError("写入失败，未保留未完成文件。") }
                offset += count
            }
        }
    }
    public static func sha256(_ url: URL) throws -> String {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw FinderToolError("只支持普通文件，不跟随符号链接。") }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty { try Task.checkCancellation(); hash.update(data: data) }
        var after = stat()
        guard lstat(url.path, &after) == 0, after.st_ino == info.st_ino, after.st_dev == info.st_dev, after.st_size == info.st_size, after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec, after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else { throw FinderToolError("计算期间文件发生变化，请重新计算。") }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
