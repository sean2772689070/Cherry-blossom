import Foundation
import CryptoKit
import Darwin

extension SafeJunkPolicy {
    public static func isPhysicalPath(_ url: URL) -> Bool {
        guard let resolved = realpath(url.path, nil) else { return false }
        defer { free(resolved) }
        return String(cString: resolved) == url.path
    }
    public static func recognizes(_ url: URL, environment: JunkEnvironment = .init()) -> Bool { rules(environment).contains { permittedShape(url, rule: $0, environment: environment) } }
    static func relativePath(_ url: URL, under root: URL) -> String? {
        let path = url.path, base = root.path
        guard path.hasPrefix(base + "/") else { return nil }
        let value = String(path.dropFirst(base.count + 1))
        guard !value.isEmpty, !value.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) else { return nil }
        return value
    }
    static func permittedShape(_ url: URL, rule: JunkRule, environment: JunkEnvironment) -> Bool {
        let root = environment.home.appendingPathComponent(rule.relativeRoot)
        guard !protectedName(url), let relative = relativePath(url, under: root), rule.matches(relative) else { return false }
        if rule.id == "go.build" {
            let parts = relative.split(separator: "/")
            guard parts.count == 2, parts[1].hasPrefix(parts[0]) else { return false }
        }
        return true
    }
    static func contentMatches(_ fd: Int32, url: URL, rule: JunkRule, deadline: Double? = nil) -> Bool {
        switch rule.content {
        case .chromium:
            var bytes = [UInt8](repeating: 0, count: 24), stamp = stat()
            guard pread(fd, &bytes, bytes.count, 0) == bytes.count, fstat(fd, &stamp) == 0 else { return false }
            func number(_ start: Int, _ length: Int) -> UInt64 { (0..<length).reduce(0) { $0 | UInt64(bytes[start + $1]) << ($1 * 8) } }
            let keyLength = number(12, 4)
            guard number(0, 8) == 0xfcfb6d1ba7725c30, number(8, 4) == 9, keyLength > 0, keyLength <= 8192, stamp.st_size >= 48 + Int64(keyLength) else { return false }
            var footer = [UInt8](repeating: 0, count: 24)
            guard pread(fd, &footer, footer.count, stamp.st_size - 24) == footer.count else { return false }
            let magic = (0..<8).reduce(UInt64(0)) { $0 | UInt64(footer[$1]) << ($1 * 8) }
            return magic == 0xf4fa6f45970d41d8
        case .npmContent, .goContent:
            var stamp = stat()
            guard fstat(fd, &stamp) == 0, stamp.st_size > 0, stamp.st_size <= 16 * 1024 * 1024 else { return false }
            var offset: Int64 = 0, bytes = [UInt8](repeating: 0, count: 65536), sha256 = SHA256(), sha512 = SHA512()
            while offset < stamp.st_size {
                if Task.isCancelled || deadline.map({ ProcessInfo.processInfo.systemUptime >= $0 }) == true { return false }
                let count = pread(fd, &bytes, min(bytes.count, Int(stamp.st_size - offset)), off_t(offset))
                guard count > 0 else { return false }
                bytes.withUnsafeBytes { raw in
                    let part = UnsafeRawBufferPointer(rebasing: raw.prefix(count))
                    if case .npmContent = rule.content { sha512.update(bufferPointer: part) } else { sha256.update(bufferPointer: part) }
                }
                offset += Int64(count)
            }
            if case .npmContent = rule.content {
                let digest = sha512.finalize().map { String(format: "%02x", $0) }.joined()
                return url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent + url.deletingLastPathComponent().lastPathComponent + url.lastPathComponent == digest
            }
            return String(url.lastPathComponent.dropLast(2)) == sha256.finalize().map { String(format: "%02x", $0) }.joined()
        case .clangModule:
            var bytes = [UInt8](repeating: 0, count: 4)
            return pread(fd, &bytes, 4, 0) == 4 && bytes == [0x43, 0x50, 0x43, 0x48]
        case .crashJSON, .crashText:
            var bytes = [UInt8](repeating: 0, count: 4096)
            let count = pread(fd, &bytes, bytes.count, 0)
            guard count > 0, let text = String(bytes: bytes.prefix(count), encoding: .utf8) else { return false }
            if case .crashJSON = rule.content {
                guard let line = text.split(separator: "\n").first, let data = String(line).data(using: .utf8),
                      let header = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
                return header["bug_type"] is String && header["timestamp"] is String && (header["app_name"] is String || header["name"] is String)
            }
            return text.hasPrefix("Process:") && text.contains("Identifier:") && text.contains("Date/Time:")
        }
    }
    static func hasUserMetadata(_ url: URL) -> Bool {
        do {
            let values = try url.resourceValues(forKeys: [.isAliasFileKey, .tagNamesKey])
            return values.isAliasFile == true || !(values.tagNames ?? []).isEmpty
        } catch { return true }
    }
    public static func validate(_ candidate: JunkCandidate, environment: JunkEnvironment = .init(), protection: JunkProtectionSettings, activity: JunkActivity, now: Date = Date()) throws -> JunkFileLease {
        guard !protection.protects(candidate.url), !activity.blocks(candidate) else { throw JunkSafetyError("项目已被保护或对应软件/构建进程正在运行，已保留。") }
        guard let rule = rules(environment).first(where: { $0.id == candidate.ruleID }), permittedShape(candidate.url, rule: rule, environment: environment),
              candidate.minimumDays >= rule.minimumDays, candidate.ownerBundleIDs == rule.bundleIDs, candidate.ownerProcessNames == rule.processes, now.timeIntervalSince(candidate.originalLastUse) >= Double(candidate.minimumDays) * 86400,
              !hasUserMetadata(candidate.url) else { throw JunkSafetyError("文件不再符合白名单、保留期限或用户标记规则，已保留。") }
        let lease = try JunkFileLease(url: candidate.url, root: environment.home.appendingPathComponent(rule.relativeRoot), environment: environment)
        guard lease.rootIdentity.sameObject(candidate.rootIdentity), lease.identity == candidate.identity, lease.identity.regular, lease.identity.owner == environment.uid, lease.identity.links == 1,
              contentMatches(lease.fileDescriptor, url: candidate.url, rule: rule) else { throw JunkSafetyError("扫描后文件、目录或内容已经变化，已保留，请重新扫描。") }
        return lease
    }
}

/// Keeps every ancestor open and validates paths again before an anchored rename.
/// Only ordinary single-link files may leave the cache; directories are never moved.
public final class JunkFileLease: @unchecked Sendable {
    public let url: URL
    public let rootIdentity: JunkFileIdentity
    public let identity: JunkFileIdentity
    public let fileDescriptor: Int32
    public let parentDescriptor: Int32
    private let anchors: [(URL, JunkFileIdentity, Int32)]
    private var descriptors: [Int32]
    init(url: URL, root: URL, environment: JunkEnvironment) throws {
        guard SafeJunkPolicy.isPhysicalPath(environment.home),
              SafeJunkPolicy.isPhysicalPath(url), root.path.hasPrefix(environment.home.path + "/") else { throw JunkSafetyError("清理路径含迁移链接或不在已支持的用户目录中，已保留。") }
        var owned: [Int32] = [], captured: [(URL, JunkFileIdentity, Int32)] = []
        var completed = false
        defer { if !completed { for fd in owned.reversed() { close(fd) } } }
        let first = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard first >= 0 else { throw JunkSafetyError("无法核验根目录。") }; owned.append(first)
        var parent = first, path = URL(fileURLWithPath: "/", isDirectory: true), rootStamp: JunkFileIdentity?
        let parts = url.deletingLastPathComponent().pathComponents.dropFirst()
        guard parts.count <= 128 else { throw JunkSafetyError("路径层级超出安全预算。") }
        for part in parts {
            let fd = openat(parent, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw JunkSafetyError("路径不可访问、已变化或包含链接，已保留。") }; owned.append(fd)
            var stamp = stat(); guard fstat(fd, &stamp) == 0 else { throw JunkSafetyError("目录身份不可读，已保留。") }
            path.appendPathComponent(part, isDirectory: true)
            let identity = JunkFileIdentity(stamp)
            if path.path == environment.home.path || path.path.hasPrefix(environment.home.path + "/") {
                guard identity.owner == environment.uid, identity.mode & 0o022 == 0 else { throw JunkSafetyError("用户缓存路径被其他用户共享写入，已保留。") }
            }
            captured.append((path, identity, fd)); parent = fd
            if path.path == root.path { rootStamp = identity }
        }
        guard let rootStamp, rootStamp.directory, rootStamp.owner == environment.uid, rootStamp.mode & 0o022 == 0 else { throw JunkSafetyError("缓存根目录归属或权限异常，已保留。") }
        let fd = openat(parent, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw JunkSafetyError("候选文件无法安全打开。") }; owned.append(fd)
        var stamp = stat(); guard fstat(fd, &stamp) == 0 else { throw JunkSafetyError("文件身份不可读。") }
        let identity = JunkFileIdentity(stamp)
        guard identity.regular, identity.owner == environment.uid, identity.links == 1, stamp.st_flags == 0, stamp.st_mode & 0o111 == 0 else { throw JunkSafetyError("只允许当前用户拥有的普通单链接缓存文件。") }
        self.url = url; rootIdentity = rootStamp; self.identity = identity; fileDescriptor = fd; parentDescriptor = parent
        anchors = captured; descriptors = owned; completed = true
    }
    deinit { for fd in descriptors.reversed() { close(fd) } }
    func verifyAncestors() throws {
        for (url, identity, fd) in anchors {
            var current = stat()
            guard let path = JunkFileIdentity(at: url), identity.sameObject(path), fstat(fd, &current) == 0, identity.sameObject(JunkFileIdentity(current)) else { throw JunkSafetyError("清理期间父目录发生变化，已停止。") }
        }
    }
    public func verifyLocation() throws {
        try verifyAncestors()
        var atPath = stat(), atFD = stat()
        guard fstatat(parentDescriptor, url.lastPathComponent, &atPath, AT_SYMLINK_NOFOLLOW) == 0, fstat(fileDescriptor, &atFD) == 0,
              identity.sameContent(JunkFileIdentity(atPath)), identity.sameContent(JunkFileIdentity(atFD)) else { throw JunkSafetyError("清理期间文件发生变化，已停止。") }
    }
    public func createStage(id: UUID) throws -> JunkStageLease {
        try verifyLocation()
        let name = ".CherryJunk-" + id.uuidString
        guard mkdirat(parentDescriptor, name, 0o700) == 0 else { throw JunkSafetyError("无法创建本次清理的可恢复暂存目录。") }
        let fd = openat(parentDescriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw JunkSafetyError("暂存目录无法安全打开。") }
        return JunkStageLease(source: self, name: name, fd: fd)
    }
}
public final class JunkStageLease: @unchecked Sendable {
    private let source: JunkFileLease
    private let name: String
    private let fd: Int32
    public let directory: URL
    public var file: URL { directory.appendingPathComponent(source.url.lastPathComponent) }
    init(source: JunkFileLease, name: String, fd: Int32) { self.source = source; self.name = name; self.fd = fd; directory = source.url.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true) }
    deinit { close(fd) }
    public func stage() throws {
        try source.verifyLocation()
        guard renameatx_np(source.parentDescriptor, source.url.lastPathComponent, fd, source.url.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else { throw JunkSafetyError("无法暂存已确认的文件，未覆盖任何文件。") }
        var stamp = stat()
        guard fstatat(fd, source.url.lastPathComponent, &stamp, AT_SYMLINK_NOFOLLOW) == 0,
              source.identity.sameContent(JunkFileIdentity(stamp)), let byPath = JunkFileIdentity(at: file), source.identity.sameContent(byPath) else {
            try rollback(); throw JunkSafetyError("移动前后文件身份不同，已尝试恢复原位置，未移入废纸篓。")
        }
    }
    public func verifyStaged(candidate: JunkCandidate? = nil, environment: JunkEnvironment = .init()) throws {
        try source.verifyAncestors()
        var stamp = stat()
        guard fstatat(fd, source.url.lastPathComponent, &stamp, AT_SYMLINK_NOFOLLOW) == 0, source.identity.sameContent(JunkFileIdentity(stamp)),
              let path = JunkFileIdentity(at: file), source.identity.sameContent(path), SafeJunkPolicy.isPhysicalPath(file) else { throw JunkSafetyError("暂存内容或路径已变化，保留原件供恢复。") }
        if let candidate {
            guard let rule = SafeJunkPolicy.rules(environment).first(where: { $0.id == candidate.ruleID }),
                  SafeJunkPolicy.contentMatches(source.fileDescriptor, url: candidate.url, rule: rule) else { throw JunkSafetyError("暂存后的内容不再符合缓存格式，未移入废纸篓。") }
        }
    }
    public func rollback() throws {
        guard renameatx_np(fd, source.url.lastPathComponent, source.parentDescriptor, source.url.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else { throw JunkSafetyError("原位置已冲突，文件保留在暂存目录，请从中断恢复入口核对。") }
    }
    public func removeEmptyDirectory() { _ = unlinkat(source.parentDescriptor, name, AT_REMOVEDIR) }
}
