import Foundation
import Darwin

public enum ConfigurationFile {
    public static func read(_ url: URL, limit: Int = 1_048_576) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var stamp = stat()
        guard fstat(fd, &stamp) == 0, stamp.st_mode & S_IFMT == S_IFREG, stamp.st_size >= 0, stamp.st_size <= limit else { throw CocoaError(.fileReadTooLarge) }
        var data = Data(), bytes = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(fd, &bytes, min(bytes.count, limit + 1 - data.count))
            if n == 0 { return data }
            if n < 0 { if errno == EINTR { continue }; throw POSIXError(.EIO) }
            data.append(contentsOf: bytes.prefix(n))
            guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
        }
    }
    public static func load<T: Decodable>(_ type: T.Type, at url: URL) -> (value: T?, issue: String?) {
        do { return (try JSONDecoder().decode(T.self, from: read(url)), nil) }
        catch {
            let backup = url.appendingPathExtension("last-good")
            let recovered = (try? read(backup)).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
            if recovered == nil, let error = error as? POSIXError, error.code == .ENOENT,
               !FileManager.default.fileExists(atPath: backup.path) { return (nil, nil) }
            return (recovered, recovered == nil ? "配置无法读取或版本不兼容：\(url.lastPathComponent)；请检查后重新保存。" : "配置异常，已读取上次有效备份：\(url.lastPathComponent)")
        }
    }
    public static func write(_ data: Data, to url: URL) throws {
        guard data.count <= 1_048_576 else { throw CocoaError(.fileWriteOutOfSpace) }
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let backup = url.appendingPathExtension("last-good")
        do {
            try data.write(to: backup, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        } catch { NSLog("Configuration backup unavailable: %@", error.localizedDescription) }
    }
}
