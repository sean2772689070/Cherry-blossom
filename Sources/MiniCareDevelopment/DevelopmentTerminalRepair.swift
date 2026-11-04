import Foundation
import Darwin
import MiniCareSupport
import CryptoKit

/// Only the managed block is replaced. Full startup contents stay in memory and in a private local backup.
public struct DevelopmentTerminalRepair: Equatable, Identifiable, Sendable {
    public var id: String { path }
    public let path: String
    public let snippet: String
    let original: Data?
    let replacement: Data
    let permissions: Int
    public var fingerprint: String {
        var data = Data(path.utf8)
        data.append(original == nil ? 0 : 1)
        data.append(original ?? Data()); data.append(replacement)
        data.append(Data(String(permissions).utf8))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static let start = "# >>> Cherry blossom development environment >>>"
    static let end = "# <<< Cherry blossom development environment <<<"

    public static func configuration(mise: String, uvBin: String?) -> String {
        var lines = [start, "# Keep managed runtimes ahead of standalone installations."]
        if let uvBin { lines.append("export PATH=\(DevelopmentCommand.quote(uvBin)):\"$PATH\"") }
        let executable = DevelopmentCommand.quote(mise)
        lines.append("if [[ -x \(executable) ]]; then")
        lines.append("  eval \"$(\(executable) activate zsh)\"")
        if let uvBin { lines.append("  export PATH=\(DevelopmentCommand.quote(uvBin)):\"$PATH\"") }
        // Also refresh inherited mise state: opening a shell from an old terminal must work before its first prompt.
        lines.append("  eval \"$(\(executable) env -s zsh)\"")
        lines.append("fi")
        lines.append("rehash")
        lines.append(end)
        return lines.joined(separator: "\n")
    }

    static func replacingBlock(in text: String, snippet: String) throws -> String {
        var text = text
        let starts = text.components(separatedBy: start).count - 1, ends = text.components(separatedBy: end).count - 1
        guard starts == ends, starts <= 1 else { throw DevelopmentError("终端配置中的 Cherry blossom 区块不完整，请先检查原文件。") }
        if starts == 1 {
            guard let a = text.range(of: start), let b = text.range(of: end), a.lowerBound < b.lowerBound else {
                throw DevelopmentError("终端配置中的 Cherry blossom 区块顺序无效。")
            }
            var endIndex = b.upperBound
            if endIndex < text.endIndex, text[endIndex] == "\n" { endIndex = text.index(after: endIndex) }
            text.removeSubrange(a.lowerBound..<endIndex)
        }
        // Preserve every byte outside our block, including whitespace in user shell constructs.
        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
        return text + snippet + "\n"
    }

    public static func prepare(snapshot: DevelopmentSnapshot, home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> Self {
        guard snapshot.issues.isEmpty, let mise = snapshot.managers["mise"], mise.hasPrefix("/") else {
            throw DevelopmentError("无法确认 mise 路径，请先完成环境检测。")
        }
        let directory: URL
        if let zdot = snapshot.commandEnvironment["ZDOTDIR"], !zdot.isEmpty {
            directory = URL(fileURLWithPath: DevelopmentScanner.resolvePath(zdot, relativeTo: home))
        } else { directory = home }
        let file = directory.appendingPathComponent(".zshrc").standardizedFileURL
        let (original, permissions) = try read(file)
        let text: String
        if let original {
            guard let decoded = String(data: original, encoding: .utf8) else { throw DevelopmentError("终端配置不是有效 UTF-8 文本，请手动检查。") }
            text = decoded
        } else { text = "" }
        let snippet = configuration(mise: mise, uvBin: snapshot.uvBinDirectory)
        return Self(path: file.path, snippet: snippet, original: original,
                    replacement: Data(try replacingBlock(in: text, snippet: snippet).utf8), permissions: permissions)
    }

    static func read(_ file: URL) throws -> (Data?, Int) {
        let parent = file.deletingLastPathComponent()
        guard parent.path == parent.resolvingSymlinksInPath().path else { throw DevelopmentError("终端配置目录包含链接，请手动检查该目录。") }
        var stamp = stat()
        guard lstat(file.path, &stamp) == 0 else {
            if errno == ENOENT { return (nil, 0o600) }
            throw DevelopmentError("无法读取终端配置。")
        }
        guard stamp.st_mode & S_IFMT == S_IFREG, stamp.st_uid == getuid(), stamp.st_nlink == 1 else {
            throw DevelopmentError("终端配置不是当前用户的普通独立文件；为保留链接关系，请手动检查。")
        }
        return (try ConfigurationFile.read(file), Int(stamp.st_mode & 0o777))
    }

    @discardableResult
    func apply() throws -> String? {
        let file = URL(fileURLWithPath: path)
        let (current, mode) = try Self.read(file)
        guard current == original, mode == permissions else { throw DevelopmentError("终端配置已变化，请重新预览修复。") }
        if current == replacement { return nil }
        let stage = file.deletingLastPathComponent().appendingPathComponent(".cherry-zshrc-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: stage) }
        try replacement.write(to: stage, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stage.path)
        let result = try DevelopmentCommandRunner.run(DevelopmentCommand(executable: "/bin/zsh", arguments: ["-n", stage.path]),
                                                       directory: file.deletingLastPathComponent(), environment: ["PATH": "/usr/bin:/bin"])
        _ = try result.requireSuccess()
        guard try Self.read(file).0 == original else { throw DevelopmentError("终端配置在校验时发生变化，已停止写入。") }
        var backup: String?
        if let original {
            let url = file.appendingPathExtension("cherry-backup-" + UUID().uuidString)
            try original.write(to: url, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            backup = url.path
        }
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: stage.path)
        guard try Self.read(file).0 == original else { throw DevelopmentError("终端配置在写入前发生变化，已保留当前文件与备份。") }
        guard rename(stage.path, file.path) == 0 else { throw DevelopmentError("无法写入终端配置；原文件保持不变。") }
        return backup
    }
}
