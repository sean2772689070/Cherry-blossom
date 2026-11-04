import Foundation
import Darwin
import CNativeSensors

public struct ArchivePasswordRequired: Error, LocalizedError, Sendable {
    public var errorDescription: String? { "此归档需要密码，或密码不正确。" }
    public init() {}
}
public enum SevenZipCodec {
    private static func canonical(_ url: URL) -> String {
        guard let pointer = realpath(url.path, nil) else { return url.path }
        defer { free(pointer) }; return String(cString:pointer)
    }
    public static var executable: URL { ToolsBundle.host.appendingPathComponent("Contents/Library/ArchiveCodec") }
    public static func run(_ arguments: [String], password: String? = nil, directory: URL? = nil, writeRoot: URL? = nil, consume: ((FileHandle) throws -> Void)? = nil) throws -> String {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw FinderToolError("归档编解码组件缺失，请重新安装 Cherry blossom。") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CherryCodec-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions:0o700])
        let recovery: ArchiveRecovery.Record
        do { recovery = try ArchiveRecovery.track(folder) }
        catch { try? FileManager.default.removeItem(at: folder); throw error }
        defer { try? FileManager.default.removeItem(at: folder); ArchiveRecovery.finish(recovery) }
        let log = folder.appendingPathComponent("output")
        FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions:0o600])
        let output = try FileHandle(forWritingTo: log); defer { try? output.close() }
        let input = Pipe(), process = Process()
        process.executableURL = executable; process.currentDirectoryURL = directory
        process.arguments = Array(arguments.prefix(1)) + ["-sccUTF-8", "-bsp0", "-bd", "-mmt=2"] + arguments.dropFirst()
        if let writeRoot {
            let profile = "(version 1)(allow default)(deny network*)(deny file-write* (require-all (require-not (subpath (param \"DEST\"))) (require-not (literal (param \"LOG\"))) (require-not (literal \"/dev/null\"))))"
            process.arguments = ["-D", "DEST=" + canonical(writeRoot), "-D", "LOG=" + canonical(log), "-p", profile, executable.path] + (process.arguments ?? [])
            process.executableURL = URL(fileURLWithPath:"/usr/bin/sandbox-exec")
        }
        process.standardInput = input; process.standardOutput = output; process.standardError = output
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        ArchiveResourceBudget.shared.register(process.processIdentifier)
        defer { ArchiveResourceBudget.shared.unregister(process.processIdentifier) }
        defer { if process.isRunning { process.terminate() }; try? input.fileHandleForWriting.close() }
        // Passwords cross an anonymous pipe only, never argv, environment or disk.
        if let password {
            guard !password.contains("\n"), !password.contains("\r"), password.utf8.count <= 4096 else { process.terminate(); throw FinderToolError("密码不能包含换行，且长度不能超过 4096 字节。") }
            try input.fileHandleForWriting.write(contentsOf: Data((password + "\n" + password + "\n").utf8))
        }
        try input.fileHandleForWriting.close()
        let deadline = ProcessInfo.processInfo.systemUptime + 1800
        let outputMonitor = writeRoot.map { ArchiveOutputMonitor($0) }
        defer { outputMonitor?.cancel() }
        func stop() {
            if process.isRunning { process.terminate() }
            if finished.wait(timeout: .now() + 0.5) == .timedOut && process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }
        while finished.wait(timeout: .now() + 0.2) == .timedOut {
            let now = ProcessInfo.processInfo.systemUptime
            if Task.isCancelled || now > deadline { stop(); if Task.isCancelled { throw CancellationError() }; throw FinderToolError("归档任务超过 30 分钟，已停止。") }
            do { try ArchiveResourceBudget.shared.check() } catch { stop(); throw error }
            if mc_process_footprint(process.processIdentifier) > 512 * 1024 * 1024 { stop(); throw FinderToolError("归档引擎超过 512 MiB 运行预算，已停止并保留原文件。请使用更小的归档或降低字典大小。") }
            if (try? log.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 > 32_000_000 { stop(); throw FinderToolError("归档条目或诊断输出过多。") }
            do { try outputMonitor?.poll(now: now) } catch { stop(); throw error }
        }
        process.waitUntilExit(); try output.synchronize()
        outputMonitor?.cancel()
        let inputLog = try FileHandle(forReadingFrom: log); defer { try? inputLog.close() }
        let length = try inputLog.seekToEnd(); try inputLog.seek(toOffset: length > 4096 ? length - 4096 : 0)
        let text = String(decoding: try inputLog.readToEnd() ?? Data(), as: UTF8.self)
        guard process.terminationStatus == 0 else {
            if text.localizedCaseInsensitiveContains("password") || text.contains("encrypted archive") { throw ArchivePasswordRequired() }
            if text.contains("Missing volume") || text.contains("Unexpected end") { throw FinderToolError("归档损坏或分卷不完整，请将全部分卷放在同一文件夹，从第一卷打开。") }
            throw FinderToolError("归档处理失败：" + String(text.suffix(1800)))
        }
        if let writeRoot { try checkOutput(writeRoot) }
        if let consume { try inputLog.seek(toOffset: 0); try consume(inputLog) }
        return text
    }
    static func checkOutput(_ root: URL, stopped: () -> Bool = { Task.isCancelled }, progress: ArchiveProgress? = ArchiveActivity.progress) throws {
        if let free = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, free < 256 * 1024 * 1024 { throw FinderToolError("磁盘剩余空间不足，已停止解压。") }
        var traversalError: Error?
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey], errorHandler: { _, error in traversalError = error; return false }) else { throw FinderToolError("无法核对临时输出。") }
        var bytes: Int64 = 0, count = 0
        for case let file as URL in walker {
            if stopped() { throw CancellationError() }; count += 1
            let values = try file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
            guard values.isSymbolicLink != true else { throw FinderToolError("临时输出出现链接，已停止。") }
            if values.isRegularFile == true { bytes += Int64(values.fileSize ?? 0) }
            guard count <= 100000, bytes <= 50_000_000_000 else { throw FinderToolError("实际展开超过 100,000 项或 50 GB，已停止。") }
        }
        if let traversalError { throw traversalError }
        progress?.update(phase: "实际输出（周期核对）", bytes: bytes, items: count)
    }
    private static func lines(_ handle: FileHandle, visit: (String) throws -> Void) throws {
        var pending = Data()
        while let chunk = try handle.read(upToCount: 65536), !chunk.isEmpty {
            try Task.checkCancellation(); pending.append(chunk)
            while let end = pending.firstIndex(of: 10) {
                let bytes = pending[..<end]
                guard bytes.count <= 262144 else { throw FinderToolError("归档条目名称过长。") }
                try visit(String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .newlines))
                pending.removeSubrange(...end)
            }
            guard pending.count <= 262144 else { throw FinderToolError("归档条目名称过长。") }
        }
        if !pending.isEmpty { try visit(String(decoding: pending, as: UTF8.self)) }
    }
    public static func inspect(_ input: URL, password: String?) throws -> ArchiveSummary {
        ArchiveActivity.progress?.update(phase: "预检归档条目", force: true)
        var summary = ArchiveSummary(); summary.format = input.pathExtension
        var fields: [String: String] = [:]
        func commit() throws {
            defer { fields.removeAll(keepingCapacity: true) }
            guard let path = fields["Path"] else { return }
            _ = try ArchiveTools.validatePath(path)
            if fields["Symbolic Link"]?.isEmpty == false || fields["Hard Link"]?.isEmpty == false || fields["Copy Link"]?.isEmpty == false { throw FinderToolError("此归档包含链接，已停止自动解压。") }
            guard let size = Int64(fields["Size"] ?? "0"), size >= 0, size <= 50_000_000_000 - summary.bytes else { throw FinderToolError("归档展开超过 50 GB 上限。") }
            summary.bytes += size; summary.entries += 1
            guard summary.entries <= 100000 else { throw FinderToolError("归档条目超过 100,000 项。") }
            if fields["Encrypted"] == "+" { summary.encrypted = true }
        }
        _ = try run(["l", "-slt", "-ba", "--", input.path], password: password, consume: { handle in
            try lines(handle) { line in
                if line.isEmpty { try commit(); return }
                if let range = line.range(of: " = ") {
                    let key = String(line[..<range.lowerBound])
                    guard fields[key] == nil, fields.count < 100 else { throw FinderToolError("归档条目字段重复或过多。") }
                    fields[key] = String(line[range.upperBound...])
                }
            }
            try commit()
        })
        return summary
    }
    public static func extract(_ input: URL, destination: URL, password: String?) throws {
        try FinderFileOperations.validateFolder(destination.deletingLastPathComponent())
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw FinderToolError("目标已存在，未覆盖。") }
        let summary = try inspect(input, password: password)
        if let free = try? destination.deletingLastPathComponent().resourceValues(forKeys:[.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, summary.bytes > free { throw FinderToolError("磁盘空间不足。") }
        let staging = destination.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(".CherryExtract-" + UUID().uuidString)
        try FileManager.default.createDirectory(at:staging,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let recovery: ArchiveRecovery.Record
        do { recovery = try ArchiveRecovery.track(staging, destination: destination) }
        catch { try? FileManager.default.removeItem(at: staging); throw error }
        defer { try? FileManager.default.removeItem(at:staging); ArchiveRecovery.finish(recovery) }
        _ = try run(["x", "-y", "-aos", "-o" + staging.path, "--", input.path], password:password, writeRoot:staging)
        var bytes: Int64 = 0, count = 0
        guard let walker = FileManager.default.enumerator(at:staging,includingPropertiesForKeys:[.isSymbolicLinkKey,.fileSizeKey]) else { throw FinderToolError("无法核对展开结果。") }
        for case let file as URL in walker {
            try Task.checkCancellation(); count += 1
            let values = try file.resourceValues(forKeys:[.isSymbolicLinkKey,.fileSizeKey])
            guard values.isSymbolicLink != true else { throw FinderToolError("归档包含链接，已取消。") }
            bytes += Int64(values.fileSize ?? 0)
            guard bytes <= 50_000_000_000, count <= 100_000 else { throw FinderToolError("实际展开超过限制。") }
        }
        try FileManager.default.moveItem(at:staging,to:destination)
    }
    public static func compress(_ sources: [URL], output: URL, format: String, password: String?, volumeMB: Int = 0, aes: Bool = true, excludeMacMetadata: Bool = true) throws -> URL {
        try FinderFileOperations.validateFolder(output.deletingLastPathComponent())
        guard !sources.isEmpty, Set(sources.map(\.lastPathComponent)).count == sources.count, !FileManager.default.fileExists(atPath:output.path) else { throw FinderToolError("输出已存在或没有选择文件。") }
        for source in sources {
            let resolved=source.resolvingSymlinksInPath().path
            guard !output.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(output.lastPathComponent).path.hasPrefix(resolved+"/") else { throw FinderToolError("输出不能放在待压缩文件夹内部。") }
        }
        let staging = output.deletingLastPathComponent().appendingPathComponent(".CherryCompress-" + UUID().uuidString)
        try FileManager.default.createDirectory(at:staging,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let recovery: ArchiveRecovery.Record
        do { recovery = try ArchiveRecovery.track(staging, destination: output) }
        catch { try? FileManager.default.removeItem(at: staging); throw error }
        defer { try? FileManager.default.removeItem(at:staging); ArchiveRecovery.finish(recovery) }
        var arguments = ["a", "-t" + format, "-mx=5", "-mmt=2", "-sse", "-spd", "-snl"]
        if excludeMacMetadata { arguments += ["-xr!.DS_Store", "-xr!__MACOSX", "-xr!._*"] }
        if format == "7z" { arguments += ["-md=32m"] }
        if let password, !password.isEmpty { arguments += ["-p"]; if format == "7z" { arguments += ["-mhe=on"] } else if aes { arguments += ["-mem=AES256"] } }
        if volumeMB > 0 { arguments += ["-v\(volumeMB)m"] }
        let stagedOutput = staging.appendingPathComponent(output.lastPathComponent)
        arguments += ["--", stagedOutput.path] + sources.map(\.path)
        _ = try run(arguments,password:password,writeRoot:staging)
        let files = try FileManager.default.contentsOfDirectory(at:staging,includingPropertiesForKeys:nil).sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else { throw FinderToolError("没有生成归档。") }
        var committed: [URL] = []
        do {
            for file in files {
                try Task.checkCancellation()
                let target = output.deletingLastPathComponent().appendingPathComponent(file.lastPathComponent)
                guard Darwin.link(file.path,target.path) == 0 else { throw FinderToolError("同名归档或分卷已存在，未覆盖。") }; committed.append(target)
            }
        } catch { for file in committed { try? FileManager.default.removeItem(at:file) }; throw error }
        return committed[0]
    }
}
