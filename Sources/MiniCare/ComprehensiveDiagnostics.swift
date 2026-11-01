import Foundation
import Darwin
import MiniCareCore
import CherryToolsCore
import CNativeSensors

struct ComprehensiveReport: Codable, Sendable {
    var checks: [String: Bool] = [:]
    var measurements: [String: Double] = [:]
    var errors: [String] = []
    var passed: Bool { errors.isEmpty && checks.values.allSatisfy { $0 } }
}
private final class DiagnosticMemoryPeak: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: UInt64 = 0
    func record() { let current = mc_physical_footprint(); lock.lock(); peak = max(peak, current); lock.unlock() }
    func read() -> UInt64 { lock.lock(); defer { lock.unlock() }; return peak }
}
enum ComprehensiveDiagnostics {
    static func run() async {
        let requested = Int(ProcessInfo.processInfo.environment["MINICARE_STRESS_FILES"] ?? "20000") ?? 20000
        let count = min(1_000_000, max(2000, requested))
        let location = ProcessInfo.processInfo.environment["MINICARE_STRESS_PARENT"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let reuse = ProcessInfo.processInfo.environment["MINICARE_STRESS_REUSE"].map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
        let root = reuse ?? location.appendingPathComponent("CherryComprehensive-" + UUID().uuidString)
        let report = await Task.detached(priority: .utility) {
            var report = ComprehensiveReport()
            let peak = DiagnosticMemoryPeak()
            let memorySampler = Task.detached(priority: .utility) {
                while !Task.isCancelled { peak.record(); do { try await Task.sleep(for: .milliseconds(20)) } catch { return } }
            }
            defer { memorySampler.cancel() }
            let fm = FileManager.default
            do {
                if reuse == nil { try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
                else {
                    guard root.path == root.resolvingSymlinksInPath().path, root.lastPathComponent.hasPrefix("CherryComprehensive-"), UUID(uuidString: String(root.lastPathComponent.dropFirst("CherryComprehensive-".count))) != nil else { throw AnalysisError("只允许复用之前生成的合成目录；不会修改或删除任意指定目录。") }
                }
                defer { if reuse == nil { try? fm.removeItem(at: root) } }
                let tree = root.appendingPathComponent("tree")
                if reuse == nil { try fm.createDirectory(at: tree, withIntermediateDirectories: false) }
                let folderCount = (count + 999) / 1000
                var start = ProcessInfo.processInfo.systemUptime
                if reuse == nil { for folder in 0..<folderCount {
                    try Task.checkCancellation()
                    let directory = tree.appendingPathComponent(String(format: "folder-%04d", folder))
                    try fm.createDirectory(at: directory, withIntermediateDirectories: false)
                    for item in (folder * 1000)..<min(count, (folder + 1) * 1000) {
                        let file = directory.appendingPathComponent("file-\(item)")
                        let fd = open(file.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
                        guard fd >= 0 else { throw AnalysisError("无法生成合成文件，errno=\(errno)") }; close(fd)
                    }
                }
                }
                report.measurements["fixture_creation_seconds"] = ProcessInfo.processInfo.systemUptime - start
                report.measurements["fixture_files"] = Double(count)
                start = ProcessInfo.processInfo.systemUptime
                let metadataCount = fm.fileExists(atPath: tree.appendingPathComponent(".DS_Store").path) ? 1 : 0
                report.measurements["finder_metadata_files_in_fixture"] = Double(metadataCount)
                let space = FileServices.scan(tree)
                report.measurements["space_count_including_finder_metadata"] = Double(space.count)
                report.measurements["space_seconds"] = ProcessInfo.processInfo.systemUptime - start
                peak.record(); report.measurements["process_footprint_peak_sampled_20ms_MB"] = Double(peak.read()) / 1e6
                report.measurements["space_footprint_after_MB"] = Double(mc_physical_footprint()) / 1e6
                report.checks["large_tree_exact_file_count"] = space.count == count + metadataCount && !space.cancelled && space.skipped == 0
                report.checks["directory_spill_exact_group_count"] = space.folderCount == folderCount
                report.checks["directory_result_bounded_to_100"] = space.folders.count == min(100, folderCount)
                report.checks["file_result_bounded_to_100"] = space.files.count == 100
                start = ProcessInfo.processInfo.systemUptime
                let totals = FileServices.scan(tree, includeDetails: false)
                report.measurements["totals_seconds"] = ProcessInfo.processInfo.systemUptime - start
                report.checks["totals_avoids_details_and_preserves_counts"] = totals.files.isEmpty && totals.folders.isEmpty && totals.total == space.total && totals.count == space.count
                var latencies: [Double] = []
                for _ in 0..<12 {
                    let worker = Task.detached(priority: .utility) { FileServices.scan(tree) }
                    try await Task.sleep(for: .milliseconds(20))
                    let stop = ProcessInfo.processInfo.systemUptime
                    worker.cancel()
                    let result = await worker.value
                    latencies.append(ProcessInfo.processInfo.systemUptime - stop)
                    report.checks["large_tree_cancel_returns_partial"] = (report.checks["large_tree_cancel_returns_partial"] ?? true) && result.cancelled && result.count < count
                }
                latencies.sort()
                let p95 = latencies[Int(Double(latencies.count - 1) * 0.95)]
                report.measurements["cancel_p95_seconds"] = p95
                report.checks["cancel_p95_under_500ms"] = p95 < 0.5
                let older = root.appendingPathComponent("older-" + UUID().uuidString)
                try fm.createDirectory(at: older, withIntermediateDirectories: false)
                let oldest = older.appendingPathComponent("small-oldest"), larger = older.appendingPathComponent("large-newer")
                try Data([1]).write(to: oldest); try Data(repeating: 2, count: 8192).write(to: larger)
                try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -500 * 86400)], ofItemAtPath: oldest.path)
                try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -400 * 86400)], ofItemAtPath: larger.path)
                let old = try FileAnalysis.largeOrOld(older, mode: .old, minimumBytes: 1, olderThanDays: 180, progress: ScanProgress())
                let large = try FileAnalysis.largeOrOld(older, mode: .large, minimumBytes: 1, olderThanDays: 180, progress: ScanProgress())
                report.checks["oldest_first_independent_of_size"] = old.files.first?.url == oldest
                report.checks["largest_first_independent_of_age"] = large.files.first?.url == larger
                let history = root.appendingPathComponent("history-" + UUID().uuidString)
                for i in 0..<61 {
                    let title = i % 3 == 0 ? "合成操作 · 搜索标记" : "合成操作"
                    let receipt = RemovalReceipt(id: UUID(), date: Date(timeIntervalSince1970: Double(i)), title: title, appID: "fixture.\(i)", files: [], failures: [], remaining: [], notes: [])
                    try MaintenanceHistory.save(receipt, directory: history)
                }
                let first = try MaintenanceHistory.summaries(directory: history), second = try MaintenanceHistory.summaries(directory: history, offset: 30), third = try MaintenanceHistory.summaries(directory: history, offset: 60)
                report.checks["history_pagination_no_missing_or_duplicates"] = Set((first + second + third).map(\.id)).count == 61 && first.count == 30 && second.count == 30 && third.count == 1
                let search = try MaintenanceHistory.summaries(directory: history, search: "搜索标记")
                report.checks["history_search_all_pages_unicode"] = search.count == 21 && search.allSatisfy { $0.title.contains("搜索标记") }
                report.checks["history_search_parameter_not_sql"] = try MaintenanceHistory.summaries(directory: history, search: "' OR 1=1 --").isEmpty
                var receipt = RemovalReceipt(id: UUID(), date: Date(), title: "合成大记录", appID: "fixture.large", files: [], failures: [], remaining: [], notes: [])
                guard let identity = MaintenanceIdentity(oldest) else { throw AnalysisError("合成文件不存在") }
                for i in 0..<2100 { receipt.files.append(TrashedEntry(originalPath: "/fixture/\(i)", trashPath: "/fixture-trash/\(i)", identity: identity, kind: .cache, agentLabel: nil)) }
                try MaintenanceHistory.save(receipt, directory: history)
                let page = try ReceiptDatabase.shared.entries(receipt.id, directory: history, offset: 200)
                report.checks["restore_page_bounded_and_ordinal_preserved"] = page.count == 200 && page.first?.0 == 200 && page.last?.0 == 399
                receipt.state = "restoring"; receipt.files = []
                try ReceiptDatabase.shared.recoveryState(receipt, directory: history, restoredIndex: 250)
                try ReceiptDatabase.shared.recoveryState(receipt, directory: history, restoredIndex: 250)
                let summary = try ReceiptDatabase.shared.load(directory: history, id: receipt.id).first
                report.checks["restore_single_entry_update_idempotent"] = summary?.restoredCount == 1 && summary?.recoverableCount == 2099 && summary?.movedCount == 2100 && summary?.files.isEmpty == true
                let one = ArchiveProgress(), two = ArchiveProgress()
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { ArchiveActivity.$progress.withValue(one) { ArchiveActivity.progress?.update(phase: "first", bytes: 100, force: true) } }
                    group.addTask { ArchiveActivity.$progress.withValue(two) { ArchiveActivity.progress?.update(phase: "second", bytes: 200, force: true) } }
                }
                report.checks["archive_progress_isolated_between_tasks"] = one.snapshot().bytes == 100 && two.snapshot().bytes == 200
            } catch { report.errors.append(error.localizedDescription) }
            return report
        }.value
        do {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            var object = try JSONSerialization.jsonObject(with: encoder.encode(report)) as? [String: Any] ?? [:]
            object["passed"] = report.passed
            let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            if let path = ProcessInfo.processInfo.environment["MINICARE_COMPREHENSIVE_OUTPUT"] { try data.write(to: URL(fileURLWithPath: path), options: .atomic) }
            print(String(decoding: data, as: UTF8.self))
        } catch { print("COMPREHENSIVE_ERROR=" + error.localizedDescription) }
    }
}
