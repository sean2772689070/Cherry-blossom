import Foundation
import Darwin
import MiniCareSupport

public enum DevelopmentJobKind: String, Codable, Sendable { case language, manager, terminal, legacy }
public enum DevelopmentJobStatus: String, Codable, Sendable {
    case queued, running, succeeded, attention, failed, interrupted, cancelled
    public var active: Bool { self == .queued || self == .running }
    public var title: String {
        switch self {
        case .queued: "等待处理"
        case .running: "正在执行"
        case .succeeded: "已完成"
        case .attention: "已执行，需检查"
        case .failed: "失败"
        case .interrupted: "上次执行中断"
        case .cancelled: "已取消"
        }
    }
}

public struct DevelopmentJobRequest: Codable, Equatable, Sendable {
    public let kind: DevelopmentJobKind
    public var tool: DevelopmentTool? = nil
    public var version: String? = nil
    public var channel: DevelopmentReleaseChannel? = nil
    public var expectedCurrent: String? = nil
    public var manager: String? = nil
    public var legacyID: String? = nil
    public var terminalFingerprint: String? = nil
    public var title: String {
        switch kind {
        case .language: (tool?.title ?? "语言环境") + " → " + (version ?? "")
        case .manager: (manager ?? "管理工具") + " → " + (version ?? "")
        case .terminal: "修复终端入口"
        case .legacy:
            switch legacyID {
            case "standalone-bun": "移除旧 Bun 运行时"
            case "standalone-bunx": "移除旧 bunx 入口"
            case "stale-node-alias": "修复 Node 旧入口"
            case "brew-kotlin": "移除 Homebrew 独立 Kotlin"
            default: "迁移旧 Python 环境"
            }
        }
    }
    public var key: String { kind.rawValue + ":" + (tool?.rawValue ?? manager ?? legacyID ?? "terminal") }
    public static func language(_ plan: DevelopmentPlan) -> Self {
        Self(kind: .language, tool: plan.tool, version: plan.version, channel: plan.remoteRelease?.channel, expectedCurrent: plan.previousDefaults.first,
             terminalFingerprint: plan.terminalRepair?.fingerprint)
    }
    public static func manager(_ item: DevelopmentManagerUpdate) -> Self {
        Self(kind: .manager, version: item.latest, expectedCurrent: item.current, manager: item.name)
    }
    public static func terminal(_ repair: DevelopmentTerminalRepair? = nil) -> Self { Self(kind: .terminal, terminalFingerprint: repair?.fingerprint) }
    public static func legacy(_ id: String) -> Self { Self(kind: .legacy, legacyID: id) }
}

public struct DevelopmentJob: Codable, Identifiable, Sendable {
    public let id: UUID
    public let request: DevelopmentJobRequest
    public var status: DevelopmentJobStatus = .queued
    public var created = Date()
    public var started: Date? = nil
    public var finished: Date? = nil
    public var message = "等待后台任务执行"
    public var output = ""
}

struct DevelopmentJobDocument: Codable { var jobs: [DevelopmentJob] = [] }

public struct DevelopmentJobStore: Sendable {
    public static let shared = DevelopmentJobStore(directory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MiniCare/DevelopmentJobs"))
    let directory: URL
    var queueURL: URL { directory.appendingPathComponent("queue.json") }
    var workerURL: URL { directory.appendingPathComponent("worker.lock") }

    func mutate<T>(_ body: (inout DevelopmentJobDocument) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appendingPathComponent("queue.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DevelopmentError("无法打开后台队列锁。") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw DevelopmentError("无法锁定后台队列。") }
        var document: DevelopmentJobDocument
        do { document = try JSONDecoder().decode(DevelopmentJobDocument.self, from: ConfigurationFile.read(queueURL)) }
        catch let error as POSIXError where error.code == .ENOENT { document = DevelopmentJobDocument() }
        catch { throw DevelopmentError("后台队列无法读取，已保留原记录：\(error.localizedDescription)") }
        let result = try body(&document)
        let completed = Set(document.jobs.filter { !$0.status.active }.suffix(100).map(\.id))
        // Preserve enqueue order even when two jobs share the same wall-clock timestamp.
        document.jobs.removeAll { !$0.status.active && !completed.contains($0.id) }
        let data = try JSONEncoder().encode(document)
        guard data.count <= 1_048_576 else { throw DevelopmentError("后台任务记录超过限制，请清理已完成记录。") }
        try data.write(to: queueURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: queueURL.path)
        return result
    }

    public func load() throws -> [DevelopmentJob] {
        do { return try JSONDecoder().decode(DevelopmentJobDocument.self, from: ConfigurationFile.read(queueURL)).jobs }
        catch let error as POSIXError where error.code == .ENOENT { return [] }
    }

    @discardableResult public func enqueue(_ requests: [DevelopmentJobRequest]) throws -> [DevelopmentJob] {
        guard !requests.isEmpty else { return [] }
        return try mutate { document in
            var keys = Set(document.jobs.filter { $0.status.active }.map { $0.request.key })
            let added = requests.filter { keys.insert($0.key).inserted }.map { DevelopmentJob(id: UUID(), request: $0) }
            guard document.jobs.filter({ $0.status.active }).count + added.count <= 50 else { throw DevelopmentError("待处理任务超过 50 项，请等待已有任务完成。") }
            document.jobs += added
            return added
        }
    }

    public func cancel(_ id: UUID) throws {
        try mutate { document in
            guard let i = document.jobs.firstIndex(where: { $0.id == id }), document.jobs[i].status == .queued else {
                throw DevelopmentError("仅可取消尚未开始的任务；正在安装的任务会完成当前操作。")
            }
            document.jobs[i].status = .cancelled; document.jobs[i].finished = Date(); document.jobs[i].message = "已取消等待中的任务"
        }
    }

    func update(_ id: UUID, _ edit: (inout DevelopmentJob) -> Void) throws {
        try mutate { document in
            guard let index = document.jobs.firstIndex(where: { $0.id == id }) else { throw DevelopmentError("后台任务记录已不存在。") }
            edit(&document.jobs[index])
        }
    }

    func recoverInterrupted() throws {
        try mutate { document in
            for i in document.jobs.indices where document.jobs[i].status == .running {
                document.jobs[i].status = .interrupted; document.jobs[i].finished = Date()
                document.jobs[i].message = "上次工作进程中断；请复检环境后重试，不会自动重复执行。"
            }
        }
    }

    public func clearFinished() throws { try mutate { $0.jobs.removeAll { !$0.status.active } } }

    public static func launchWorker(executable: URL) throws {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw DevelopmentError("找不到后台更新组件，请使用完整应用安装包。") }
        let process = Process(); process.executableURL = executable; process.arguments = ["--run-queue"]
        process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
    }
}

final class DevelopmentJobProgress: @unchecked Sendable {
    let store: DevelopmentJobStore, id: UUID
    private let lock = NSLock()
    private var lastWrite = Date.distantPast
    private var tail = ""
    init(store: DevelopmentJobStore, id: UUID) { self.store = store; self.id = id }
    func report(_ text: String, phase: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        let clean = text.replacingOccurrences(of: #"\x1B\[[0-9;?]*[A-Za-z]"#, with: "", options: .regularExpression)
        tail = String((tail + clean).suffix(6000))
        guard phase || Date().timeIntervalSince(lastWrite) >= 0.75 else { return }
        lastWrite = Date()
        try? store.update(id) { job in
            job.output = tail
            if phase { job.message = String(clean.suffix(600)) }
        }
    }
}

public enum DevelopmentJobWorker {
    public static func run() async throws { try await run(store: .shared, execute: execute) }

    static func run(store: DevelopmentJobStore, execute: @escaping @Sendable (DevelopmentJobRequest, DevelopmentJobProgress) async throws -> String) async throws {
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(store.workerURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DevelopmentError("无法打开后台工作进程锁。") }
        var released = false
        defer { if !released { close(fd) } }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
        try store.recoverInterrupted()
        while true {
            let next: DevelopmentJob? = try store.mutate { document in
                guard let i = document.jobs.firstIndex(where: { $0.status == .queued }) else {
                    // Release the worker lease while holding the enqueue lock: no last-item shutdown race.
                    close(fd); released = true
                    return nil
                }
                document.jobs[i].status = .running; document.jobs[i].started = Date(); document.jobs[i].message = "正在核对当前环境"
                return document.jobs[i]
            }
            guard let job = next else { return }
            let progress = DevelopmentJobProgress(store: store, id: job.id)
            do {
                let message = try await execute(job.request, progress)
                try store.update(job.id) { $0.status = .succeeded; $0.finished = Date(); $0.message = String(message.suffix(2400)) }
            } catch {
                try store.update(job.id) { $0.status = .failed; $0.finished = Date(); $0.message = String(error.localizedDescription.suffix(2400)) }
                // A failed language never blocks unrelated queued work.
            }
        }
    }

    private static func execute(_ request: DevelopmentJobRequest, progress: DevelopmentJobProgress) async throws -> String {
        let snapshot = try await DevelopmentEnvironmentService.shared.scan()
        guard snapshot.issues.isEmpty else { throw DevelopmentError("环境检测不完整：" + snapshot.issues.joined(separator: "\n")) }
        switch request.kind {
        case .language:
            guard let tool = request.tool, let version = request.version,
                  let environment = snapshot.environments.first(where: { $0.tool == tool }), !environment.externalDependency else {
                throw DevelopmentError("语言目标无效或属于保留的外部依赖。")
            }
            let current = environment.configuredVersions.first
            guard current == request.expectedCurrent || current == version else { throw DevelopmentError("默认版本已被其他操作更改，请刷新后重新选择。") }
            let plan: DevelopmentPlan
            if let channel = request.channel, current != version {
                guard let report = DevelopmentUpdateStorage.load() else { throw DevelopmentError("更新清单已失效，请重新检测。") }
                plan = try DevelopmentPlanner.updatePlan(tool: tool, release: DevelopmentRelease(version: version, channel: channel), snapshot: snapshot, report: report)
            } else { plan = try DevelopmentPlanner.plan(tool: tool, version: version, snapshot: snapshot) }
            if let repair = plan.terminalRepair, repair.fingerprint != request.terminalFingerprint {
                throw DevelopmentError("终端配置在入队后发生变化，请重新预览，避免覆盖后续修改。")
            }
            progress.report("正在设置 \(tool.title) \(version)", phase: true)
            let updated = try await DevelopmentEnvironmentService.shared.apply(plan, progress: { progress.report($0) })
            let issues = updated.environments.first { $0.tool == tool }?.issues ?? ["未读到更新后的环境"]
            guard updated.issues.isEmpty, issues.isEmpty else { throw DevelopmentError("命令已执行，复检仍需处理：" + (issues + updated.issues).joined(separator: "\n")) }
            return "\(tool.title) \(version) 已完成，实际环境复检通过。"
        case .manager:
            guard let name = request.manager, let target = request.version, let report = DevelopmentUpdateStorage.load(),
                  Date().timeIntervalSince(report.checkedAt) < 24 * 3600,
                  let item = report.managers?.first(where: { $0.name == name && $0.latest == target }),
                  let path = snapshot.managers[name] else { throw DevelopmentError("管理工具更新清单已失效，请重新检测。") }
            let current = try DevelopmentManagerUpdates.version(path, snapshot: snapshot)
            if current == target { return "\(name) 已是 \(current)。" }
            guard current == request.expectedCurrent else { throw DevelopmentError("管理工具版本已变化，请重新检测。") }
            var env = snapshot.commandEnvironment; env["HOMEBREW_NO_INSTALL_CLEANUP"] = "1"; env["HOMEBREW_NO_AUTOREMOVE"] = "1"
            for command in try DevelopmentManagerUpdates.commands(item, snapshot: snapshot) {
                progress.report("执行：" + command.display, phase: true)
                _ = try DevelopmentCommandRunner.run(command, directory: FileManager.default.homeDirectoryForCurrentUser, environment: env,
                    timeout: 900, outputLimit: 256 * 1024, progress: { progress.report($0) }).requireSuccess()
            }
            let after = try DevelopmentManagerUpdates.version(path, snapshot: snapshot)
            guard after == target || DevelopmentVersions.newer(after, than: target, tool: .node) else { throw DevelopmentError("\(name) 更新后版本不符合目标，请复检。") }
            var refreshed = report
            if let index = refreshed.managers?.firstIndex(where: { $0.name == name }) { refreshed.managers?[index].current = after }
            refreshed.catalogNeedsRefresh = true
            try DevelopmentUpdateStorage.save(refreshed)
            return "\(name) 已通过 \(item.source) 更新至 \(after)。请重新检测语言版本以使用最新目录。"
        case .terminal:
            let plan = try DevelopmentTerminalRepair.prepare(snapshot: snapshot)
            if let fingerprint = request.terminalFingerprint, fingerprint != plan.fingerprint {
                throw DevelopmentError("终端配置在入队后发生变化，请重新预览。")
            }
            let updated = try await DevelopmentEnvironmentService.shared.repairTerminal(plan)
            let issues = updated.environments.filter(\.hasRuntimeMismatch)
            guard issues.isEmpty else { throw DevelopmentError("配置已备份并更新，仍需检查：" + issues.map { $0.tool.title }.joined(separator: "、")) }
            return "终端入口已修复，新登录 shell 核对通过。已有终端或 IDE 请重新打开。"
        case .legacy:
            guard let id = request.legacyID else { throw DevelopmentError("旧环境目标无效。") }
            return try DevelopmentLegacyService.remove(id: id, snapshot: snapshot, progress: { progress.report($0, phase: true) })
        }
    }
}
