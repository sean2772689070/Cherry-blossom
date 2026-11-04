import Foundation
import AppKit
import Darwin
import CNativeSensors
import MiniCareCore

enum JunkActivityReader {
    private final class Names { var values = Set<String>() }
    static func startTime(_ pid: Int32) -> UInt64 { mc_process_start_time(pid) }
    static func capture() -> JunkActivity {
        let ids = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let names = Names()
        var reliable = false
        // A process can disappear or be between fork/exec during enumeration.
        // Retry a bounded number of snapshots; retaining earlier names is conservative.
        for _ in 0..<3 {
            reliable = mc_visit_process_names(getuid(), { name, context in
                guard let name, let context else { return }
                Unmanaged<Names>.fromOpaque(context).takeUnretainedValue().values.insert(String(cString: name))
            }, Unmanaged.passUnretained(names).toOpaque())
            if reliable { break }
        }
        return JunkActivity(bundleIDs: ids, processNames: names.values, reliable: reliable)
    }
}
enum JunkCleanupExecutor {
    /// Called only after the user confirms an explicit subset of a recent scan.
    static func execute(_ scan: JunkScanResult, selected: Set<String>, environment: JunkEnvironment = .init(), historyDirectory: URL = MaintenanceHistory.root, pendingDirectory: URL = JunkPendingStore.root,
                        protection: @Sendable () throws -> JunkProtectionSettings = { try .load() },
                        activity: @Sendable () -> JunkActivity = { JunkActivityReader.capture() },
                        beforeStage: ((JunkCandidate) throws -> Void)? = nil,
                        afterStage: ((JunkCandidate, URL) throws -> Void)? = nil) throws -> RemovalReceipt {
        guard !scan.cancelled, scan.policyVersion == SafeJunkPolicy.version, Date().timeIntervalSince(scan.created) >= -5, Date().timeIntervalSince(scan.created) <= 900,
              !selected.isEmpty, selected.count <= 500, selected.isSubset(of: Set(scan.candidates.map(\.id))) else { throw AnalysisError("请重新扫描并明确选择1–500个候选文件；已取消、过期或未知结果不能执行。") }
        let chosen = scan.candidates.filter { selected.contains($0.id) }
        _ = try protection()
        var receipt = RemovalReceipt(id: UUID(), date: Date(), title: "垃圾清理 · 安全规则", appID: nil, files: [], failures: [], remaining: [], notes: ["规则版本 " + SafeJunkPolicy.version + "；只移动本次确认的普通文件，保留目录、未知文件、近期文件和重要数据。"])
        receipt.state = .running; receipt.estimatedBytes = chosen.reduce(0) { $0 + $1.allocatedBytes }; receipt.plannedPaths = chosen.map(\.id)
        try MaintenanceHistory.save(receipt, directory: historyDirectory)
        for candidate in chosen {
            if Task.isCancelled { receipt.notes.append("用户停止了本次清理；已完成项保留恢复记录，未完成项保留原位置。"); break }
            var staged: JunkStageLease?, record: JunkPendingRecord?
            let id = UUID()
            JunkPendingStore.begin(id)
            defer { JunkPendingStore.end(id) }
            do {
                let lease = try SafeJunkPolicy.validate(candidate, environment: environment, protection: protection(), activity: activity())
                try beforeStage?(candidate)
                let stage = try lease.createStage(id: id); staged = stage
                var intent = JunkPendingRecord(id: id, originalPath: candidate.url.path, stageDirectory: stage.directory.path, identity: candidate.identity, created: Date(), pid: getpid(), processStarted: mc_process_start_time(getpid()), receiptID: receipt.id)
                record = intent
                try JunkPendingStore.save(intent, directory: pendingDirectory)
                try stage.stage()
                intent.phase = .staged; record = intent; try JunkPendingStore.save(intent, directory: pendingDirectory)
                try afterStage?(candidate, stage.file)
                guard !(try protection()).protects(candidate.url), !activity().blocks(candidate) else { throw AnalysisError("清理期间名单或应用状态变化，文件将保留并恢复原位置。") }
                try stage.verifyStaged(candidate: candidate, environment: environment)
                _ = try MaintenanceHistory.moveToTrash(stage.file, kind: .cache, receipt: &receipt, directory: historyDirectory, originalURL: candidate.url)
                intent.phase = .trashed; intent.trashPath = receipt.files.last?.trashPath; record = intent
                try JunkPendingStore.save(intent, directory: pendingDirectory)
                stage.removeEmptyDirectory(); try JunkPendingStore.finish(intent, directory: pendingDirectory)
                record = nil
            } catch {
                receipt.failures.append(candidate.url.path + "：" + error.localizedDescription)
                if let stage = staged, JunkFileIdentity(at: stage.file) != nil {
                    do { try stage.rollback(); stage.removeEmptyDirectory(); if let record { try JunkPendingStore.finish(record, directory: pendingDirectory) } }
                    catch { receipt.notes.append("暂存原件已保留，需从中断恢复入口核对：" + stage.directory.path) }
                } else if let stage = staged { stage.removeEmptyDirectory(); if let record, JunkFileIdentity(at: candidate.url) != nil { try? JunkPendingStore.finish(record, directory: pendingDirectory) } }
            }
        }
        let moved = Set(receipt.files.map(\.originalPath))
        receipt.remaining = chosen.filter { !moved.contains($0.id) }.map(\.id)
        receipt.state = receipt.failures.isEmpty && receipt.remaining.isEmpty ? .completed : .partial
        try MaintenanceHistory.save(receipt, directory: historyDirectory)
        return receipt
    }
}
