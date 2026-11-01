import Foundation
import CArchive
import Darwin

public struct ArchiveSummary: Sendable {
    public var entries = 0
    public var bytes: Int64 = 0
    public var format = ""
    public var encrypted = false
    public init() {}
}
public enum ArchiveTools {
    static func checkFreeSpace(_ root: URL) throws {
        if let free = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, free < 256 * 1024 * 1024 { throw FinderToolError("目标磁盘剩余空间不足，已停止当前归档任务。") }
    }
    private static func failure(_ archive: OpaquePointer?, fallback: String = "归档操作失败。") -> FinderToolError {
        FinderToolError(archive_error_string(archive).map { String(cString: $0) } ?? fallback)
    }
    public static func validatePath(_ value: String) throws -> String {
        let normalized = value.replacingOccurrences(of: "\\", with: "/")
        guard !normalized.hasPrefix("/"), !normalized.contains("\0"), !normalized.split(separator: "/").contains(".."),
              normalized.range(of: #"^[A-Za-z]:"#, options: .regularExpression) == nil else { throw FinderToolError("归档包含不安全的路径，已取消：\(value)") }
        let pieces = normalized.split(separator: "/").filter { $0 != "." }
        guard !pieces.isEmpty else { throw FinderToolError("归档条目路径为空。") }
        return pieces.joined(separator: "/")
    }
    private static func open(_ input: URL, password: String?) throws -> OpaquePointer {
        guard let reader = archive_read_new() else { throw FinderToolError("无法分配解压器。") }
        archive_read_support_filter_all(reader); archive_read_support_format_all(reader)
        if let password, !password.isEmpty { archive_read_add_passphrase(reader, password) }
        guard archive_read_open_filename(reader, input.path, 65536) == ARCHIVE_OK else { let error = failure(reader); archive_read_free(reader); throw error }
        return reader
    }
    public static func inspect(_ input: URL, password: String? = nil) throws -> ArchiveSummary {
        let reader = try open(input, password: password); defer { archive_read_free(reader) }
        var entry: OpaquePointer?, result = ArchiveSummary()
        ArchiveActivity.progress?.update(phase: "预检条目与路径", force: true)
        while true {
            try Task.checkCancellation()
            let status = archive_read_next_header(reader, &entry)
            if status == ARCHIVE_EOF { break }
            guard status >= ARCHIVE_WARN, let entry, let name = archive_entry_pathname(entry) else { throw failure(reader) }
            let rawName = String(cString: name)
            if [".", "./"].contains(rawName), archive_entry_filetype(entry) == mode_t(S_IFDIR) { continue }
            _ = try validatePath(rawName)
            result.entries += 1
            guard result.entries <= 100_000 else { throw FinderToolError("归档超过 100,000 个条目，请使用分卷或缩小范围。") }
            let size = archive_entry_size(entry)
            guard size >= 0, result.bytes <= Int64.max - size else { throw FinderToolError("归档条目大小无效。") }
            result.bytes += size
            ArchiveActivity.progress?.update(phase: "预检条目与路径", bytes: result.bytes, items: result.entries)
            if archive_entry_is_encrypted(entry) == 1 { result.encrypted = true }
            archive_read_data_skip(reader)
        }
        result.format = archive_format_name(reader).map { String(cString: $0) } ?? "未知"
        return result
    }
    public static func compress(_ sources: [URL], output: URL, format: String = "zip", password: String? = nil, aes: Bool = false, excludeMacMetadata: Bool = true) throws {
        let sources = sources.map { $0.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent($0.lastPathComponent) }
        let output = output.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(output.lastPathComponent)
        guard !sources.isEmpty, Set(sources.map(\.lastPathComponent)).count == sources.count else { throw FinderToolError("请选择文件；不同位置的同名顶层项目不能合并到同一个归档。") }
        try FinderFileOperations.validateFolder(output.deletingLastPathComponent())
        guard !FileManager.default.fileExists(atPath: output.path) else { throw FinderToolError("目标归档已经存在，未覆盖。") }
        let temporary = output.deletingLastPathComponent().appendingPathComponent(".CherryArchive-" + UUID().uuidString)
        let fd = Darwin.open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw FinderToolError("无法创建临时归档。") }
        let recovery: ArchiveRecovery.Record
        do { recovery = try ArchiveRecovery.track(temporary, destination: output) }
        catch { Darwin.close(fd); try? FileManager.default.removeItem(at: temporary); throw error }
        defer { Darwin.close(fd); try? FileManager.default.removeItem(at: temporary); ArchiveRecovery.finish(recovery) }
        guard let writer = archive_write_new() else { throw FinderToolError("无法分配压缩器。") }
        defer { archive_write_free(writer) }
        let setup: Int32
        switch format {
        case "zip": setup = archive_write_set_format_zip(writer)
        case "7z": setup = archive_write_set_format_7zip(writer)
        case "tar": setup = archive_write_set_format_pax_restricted(writer)
        case "tar.gz": setup = archive_write_set_format_pax_restricted(writer); archive_write_add_filter_gzip(writer)
        case "tar.xz": setup = archive_write_set_format_pax_restricted(writer); archive_write_add_filter_xz(writer)
        default: throw FinderToolError("当前原生压缩不支持该格式。")
        }
        guard setup == ARCHIVE_OK else { throw failure(writer) }
        if let password, !password.isEmpty {
            guard format == "zip" else { throw FinderToolError("当前仅对 ZIP 提供密码加密；不会生成未加密的替代文件。") }
            guard archive_write_set_passphrase(writer, password) == ARCHIVE_OK,
                  archive_write_set_options(writer, aes ? "zip:encryption=aes256" : "zip:encryption=traditional") == ARCHIVE_OK else { throw failure(writer) }
        }
        guard archive_write_open_fd(writer, fd) == ARCHIVE_OK else { throw failure(writer) }
        var count = 0, processed: Int64 = 0
        var lastResourceCheck = 0.0
        func write(_ url: URL, name: String) throws {
            try Task.checkCancellation()
            count += 1; guard count <= 100_000 else { throw FinderToolError("项目超过 100,000 个条目。") }
            _ = try validatePath(name)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw FinderToolError("文件无法读取：\(url.lastPathComponent)") }
            guard let entry = archive_entry_new() else { throw FinderToolError("无法创建归档条目。") }
            defer { archive_entry_free(entry) }
            archive_entry_set_pathname(entry, name)
            archive_entry_copy_stat(entry, &info)
            let type = info.st_mode & S_IFMT
            if type == S_IFLNK {
                let target = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
                archive_entry_set_symlink(entry, target); archive_entry_set_size(entry, 0)
            } else if type == S_IFDIR { archive_entry_set_size(entry, 0) }
            else if type != S_IFREG { return }
            guard archive_write_header(writer, entry) >= ARCHIVE_WARN else { throw failure(writer) }
            if type == S_IFREG {
                let inputFD = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                guard inputFD >= 0 else { throw FinderToolError("待压缩文件无法安全打开。") }
                let input = FileHandle(fileDescriptor: inputFD, closeOnDealloc: true); defer { try? input.close() }
                var opened = stat()
                guard fstat(inputFD, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino, opened.st_size == info.st_size, opened.st_mode & S_IFMT == S_IFREG else { throw FinderToolError("文件在打开期间变化。") }
                while let data = try input.read(upToCount: 65536), !data.isEmpty {
                    try Task.checkCancellation()
                    processed += Int64(data.count)
                    ArchiveActivity.progress?.update(phase: "读取源文件并压缩", bytes: processed, items: count)
                    if ProcessInfo.processInfo.systemUptime - lastResourceCheck > 1 {
                        lastResourceCheck = ProcessInfo.processInfo.systemUptime
                        try ArchiveResourceBudget.shared.check()
                        try checkFreeSpace(output.deletingLastPathComponent())
                    }
                    try data.withUnsafeBytes { buffer in
                        var offset = 0
                        while offset < buffer.count {
                            let count = archive_write_data(writer, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                            guard count > 0 else { throw failure(writer) }; offset += count
                        }
                    }
                }
                var after = stat()
                guard lstat(url.path, &after) == 0, after.st_size == info.st_size, after.st_ino == info.st_ino, after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec, after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else { throw FinderToolError("文件在压缩期间发生变化，已取消。") }
            }
        }
        for source in sources {
            guard !output.path.hasPrefix(source.path + "/") else { throw FinderToolError("归档输出不能放在待压缩文件夹内部。") }
            try write(source, name: source.lastPathComponent)
            var info = stat(); guard lstat(source.path, &info) == 0 else { continue }
            if info.st_mode & S_IFMT == S_IFDIR {
                var traversalError: Error?
                guard let walker = FileManager.default.enumerator(at: source, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [], errorHandler: { _, error in traversalError = error; return false }) else { throw FinderToolError("无法读取待压缩文件夹。") }
                for case let rawURL as URL in walker {
                    let url = rawURL.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(rawURL.lastPathComponent)
                    if let traversalError { throw traversalError }
                    if excludeMacMetadata && ([".DS_Store", "__MACOSX"].contains(url.lastPathComponent) || url.lastPathComponent.hasPrefix("._")) { walker.skipDescendants(); continue }
                    let relative = String(url.path.dropFirst(source.path.count + 1))
                    try write(url, name: source.lastPathComponent + "/" + relative)
                }
                if let traversalError { throw traversalError }
            }
        }
        guard archive_write_close(writer) == ARCHIVE_OK, fsync(fd) == 0 else { throw failure(writer) }
        guard Darwin.link(temporary.path, output.path) == 0 else { throw FinderToolError("目标位置出现同名文件或写入失败，未覆盖。") }
    }
    public static func extract(_ input: URL, destination: URL, password: String? = nil, expandedLimit: Int64 = 50_000_000_000) throws {
        try FinderFileOperations.validateFolder(destination.deletingLastPathComponent())
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw FinderToolError("目标文件夹已经存在，请选择其他名称，避免覆盖原文件。") }
        let summary = try inspect(input, password: password)
        guard summary.bytes <= expandedLimit else { throw FinderToolError("展开大小超过本次 50 GB 上限，请先确认归档内容。") }
        if let values = try? destination.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]), let free = values.volumeAvailableCapacityForImportantUsage, summary.bytes > free { throw FinderToolError("目标磁盘可用空间不足。") }
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".CherryExtract-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let recovery: ArchiveRecovery.Record
        do { recovery = try ArchiveRecovery.track(staging, destination: destination) }
        catch { try? FileManager.default.removeItem(at: staging); throw error }
        defer { try? FileManager.default.removeItem(at: staging); ArchiveRecovery.finish(recovery) }
        let reader = try open(input, password: password); defer { archive_read_free(reader) }
        var entry: OpaquePointer?, total: Int64 = 0, count = 0
        var buffer = [UInt8](repeating: 0, count: 65536)
        var lastResourceCheck = 0.0
        var links: [(URL, String, Bool)] = []
        var directoryModes: [(URL, Int)] = []
        var seen: Set<String> = []
        func safeParents(_ file: URL) throws {
            let components = file.deletingLastPathComponent().pathComponents.dropFirst(staging.pathComponents.count)
            var current = staging
            for component in components {
                current.appendPathComponent(component)
                var value = stat()
                if lstat(current.path, &value) == 0 {
                    guard value.st_mode & S_IFMT == S_IFDIR else { throw FinderToolError("归档试图通过非目录路径写入。") }
                } else { try FileManager.default.createDirectory(at: current, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
            }
        }
        while true {
            try Task.checkCancellation()
            let status = archive_read_next_header(reader, &entry)
            if status == ARCHIVE_EOF { break }
            guard status >= ARCHIVE_WARN, let entry, let path = archive_entry_pathname(entry) else { throw failure(reader) }
            count += 1; guard count <= 100_000 else { throw FinderToolError("归档条目过多。") }
            let rawName = String(cString: path)
            if [".", "./"].contains(rawName), archive_entry_filetype(entry) == mode_t(S_IFDIR) { continue }
            let relative = try validatePath(rawName)
            guard seen.insert(relative).inserted else { throw FinderToolError("归档包含重复路径，未覆盖任何已有条目。") }
            let output = staging.appendingPathComponent(relative)
            try safeParents(output)
            let type = archive_entry_filetype(entry), mode = Int(archive_entry_perm(entry) & 0o777)
            if let link = archive_entry_symlink(entry) {
                let target = String(cString: link)
                guard !target.hasPrefix("/"), !target.contains("\\"), output.deletingLastPathComponent().appendingPathComponent(target).standardizedFileURL.path.hasPrefix(staging.path + "/") else { throw FinderToolError("归档包含指向目标目录以外的链接。") }
                links.append((output, target, false)); continue
            }
            if let link = archive_entry_hardlink(entry) { links.append((output, try validatePath(String(cString: link)), true)); continue }
            if type == mode_t(S_IFDIR) {
                var existing = stat()
                if lstat(output.path, &existing) == 0 { guard existing.st_mode & S_IFMT == S_IFDIR else { throw FinderToolError("归档目录与文件路径冲突。") } }
                else { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
                directoryModes.append((output, mode)); continue
            }
            guard type == mode_t(S_IFREG) else { throw FinderToolError("归档包含不支持的设备或特殊文件。") }
            let fd = Darwin.open(output.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw FinderToolError("归档包含重复路径，或文件无法创建。") }
            do {
                while true {
                    try Task.checkCancellation()
                    let size = archive_read_data(reader, &buffer, buffer.count)
                    if size == 0 { break }
                    guard size > 0 else { throw failure(reader) }
                    total += Int64(size)
                    ArchiveActivity.progress?.update(phase: "实际展开", bytes: total, total: summary.bytes, items: count)
                    if ProcessInfo.processInfo.systemUptime - lastResourceCheck > 1 {
                        lastResourceCheck = ProcessInfo.processInfo.systemUptime
                        try ArchiveResourceBudget.shared.check(); try checkFreeSpace(staging)
                    }
                    guard total <= expandedLimit else { throw FinderToolError("实际展开大小超过限制，已取消。") }
                    try buffer.withUnsafeBytes { bytes in
                        var offset = 0
                        while offset < size { let written = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), size - offset); guard written > 0 else { throw FinderToolError("目标磁盘写入失败。") }; offset += written }
                    }
                }
                guard fsync(fd) == 0 else { throw FinderToolError("目标文件写入未完成。") }
                fchmod(fd, mode_t(mode))
                let date = Date(timeIntervalSince1970: Double(archive_entry_mtime(entry)))
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: output.path)
                Darwin.close(fd)
            } catch { Darwin.close(fd); throw error }
        }
        for (output, target, hard) in links {
            try safeParents(output)
            if hard {
                let source = staging.appendingPathComponent(target); var info = stat()
                guard lstat(source.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw FinderToolError("归档硬链接的目标不可用。") }
                try FileManager.default.linkItem(at: source, to: output)
            } else { try FileManager.default.createSymbolicLink(atPath: output.path, withDestinationPath: target) }
        }
        for (directory, mode) in directoryModes.reversed() { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: directory.path) }
        try FileManager.default.moveItem(at: staging, to: destination)
    }
}
