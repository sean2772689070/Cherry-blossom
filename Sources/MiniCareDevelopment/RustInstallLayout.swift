import Foundation
import Darwin

/// rustup renames unpacked components into toolchains. Both directories must
/// reside on the same device, including when storage migration linked toolchains.
enum RustInstallLayout {
    static func prepare(home: URL, environment: [String: String],
                        device: (URL) throws -> UInt64 = deviceID) throws -> String? {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: environment["RUSTUP_HOME"] ?? home.appendingPathComponent(".rustup").path)
        let toolchains = root.appendingPathComponent("toolchains").resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: toolchains.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        let temporary = root.appendingPathComponent("tmp")
        let existing = fm.fileExists(atPath: temporary.path)
        if try device(existing ? temporary.resolvingSymlinksInPath() : root) == device(toolchains) { return nil }
        // Never move or delete an in-progress extraction. A retry after rustup
        // has rolled back leaves an empty directory, as in the reported failure.
        if existing, !(try fm.contentsOfDirectory(atPath: temporary.path)).isEmpty {
            throw DevelopmentError("Rust 临时目录与工具链不在同一磁盘，且仍有安装文件。请等待其他 rustup 操作结束后重试；原文件已保留：\(temporary.path)")
        }
        let target = toolchains.deletingLastPathComponent().appendingPathComponent(".cherry-rustup-tmp", isDirectory: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let attributes = try fm.attributesOfItem(atPath: target.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              try device(target) == device(toolchains) else {
            throw DevelopmentError("无法准备与 Rust 工具链同卷的安全临时目录。")
        }
        let link = root.appendingPathComponent(".cherry-tmp-link-" + UUID().uuidString)
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        defer { try? fm.removeItem(at: link) }
        if existing {
            // rmdir is atomic and refuses a directory that became nonempty.
            // Preserve existing custom links rather than silently replacing them.
            let source = try fm.attributesOfItem(atPath: temporary.path)
            guard source[.type] as? FileAttributeType == .typeDirectory, rmdir(temporary.path) == 0 else {
                throw DevelopmentError("Rust 临时目录正在使用或是自定义链接，未修改。请检查：\(temporary.path)")
            }
        }
        do { try fm.moveItem(at: link, to: temporary) }
        catch {
            if existing { try? fm.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
            throw error
        }
        return "已修复 Rust 跨磁盘安装：临时目录与工具链现在位于同一卷。"
    }

    static func deviceID(_ url: URL) throws -> UInt64 {
        var value = stat()
        guard stat(url.path, &value) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return UInt64(UInt32(bitPattern: value.st_dev))
    }
}
