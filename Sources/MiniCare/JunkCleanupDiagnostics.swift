import Foundation
import Darwin
import MiniCareCore
import CNativeSensors

enum JunkCleanupDiagnostics {
    static func run() async {
        let data = await Task.detached(priority: .utility) { () -> Data? in
            var checks: [String: Bool] = [:], errors: [String] = []
            let fm = FileManager.default
            let home = FileServices.home.appendingPathComponent("Library/Caches/local.sean.MiniCare.JunkFixture-" + UUID().uuidString)
            let environment = JunkEnvironment(home: home)
            let cache = home.appendingPathComponent("Library/Caches/Google/Chrome/Default/Cache/Cache_Data")
            let history = home.appendingPathComponent("history"), pending = home.appendingPathComponent("pending")
            var trashPaths: [String] = []
            func chromium(_ name: String) throws -> URL {
                try fm.createDirectory(at: cache, withIntermediateDirectories: true, attributes: [.posixPermissions:0o700])
                let url = cache.appendingPathComponent(name), key = Data("https://example.invalid/fixture".utf8)
                var data = Data()
                func put(_ value: UInt64,_ count: Int) { for i in 0..<count { data.append(UInt8(truncatingIfNeeded:value >> (8*i))) } }
                put(0xfcfb6d1ba7725c30,8);put(9,4);put(UInt64(key.count),4);put(0,4);put(0,4);data.append(key);data.append(Data(repeating:42,count:200));put(0xf4fa6f45970d41d8,8);put(0,4);put(0,4);put(0,4);put(0,4)
                try data.write(to:url)
                var times = [timeval(tv_sec:Int(Date().timeIntervalSince1970)-100*86400,tv_usec:0),timeval(tv_sec:Int(Date().timeIntervalSince1970)-100*86400,tv_usec:0)]
                guard utimes(url.path,&times)==0 else { throw AnalysisError("fixture时间设置失败") }
                return url
            }
            func scan() -> JunkScanResult { SafeJunkScanner.scan(environment:environment,activity:.init()) }
            func execute(_ result: JunkScanResult,_ ids: Set<String>, protection: @escaping @Sendable () throws -> JunkProtectionSettings = { .init() }, activity: @escaping @Sendable () -> JunkActivity = { .init() }, before: ((JunkCandidate)throws->Void)? = nil, after: ((JunkCandidate,URL)throws->Void)? = nil) throws -> RemovalReceipt {
                let receipt = try JunkCleanupExecutor.execute(result,selected:ids,environment:environment,historyDirectory:history,pendingDirectory:pending,protection:protection,activity:activity,beforeStage:before,afterStage:after)
                trashPaths += receipt.files.compactMap(\.trashPath)
                return receipt
            }
            do {
                defer {
                    // Only exact generated fixture paths are removed; never enumerate a user's Trash.
                    for path in trashPaths { if let identity=MaintenanceIdentity(URL(fileURLWithPath:path)), !identity.isLink { try? fm.removeItem(atPath:path) } }
                    try? fm.removeItem(at:home)
                }
                let a=try chromium("0123456789abcdef_0"), b=try chromium("0123456789abcdee_0")
                let important=cache.appendingPathComponent("important.pdf"), database=cache.appendingPathComponent("session.sqlite")
                try Data("important document".utf8).write(to:important);try Data("database bytes".utf8).write(to:database)
                let result=scan()
                checks["scan_only_verified_cache_files"] = Set(result.candidates.map(\.id)) == [a.path,b.path]
                do { _=try execute(result,[]);checks["empty_selection_rejected"]=false } catch { checks["empty_selection_rejected"]=true }
                do { _=try execute(result,[important.path]);checks["unknown_selection_rejected"]=false } catch { checks["unknown_selection_rejected"]=true }
                var expired=result;expired.created=Date(timeIntervalSinceNow:-1000)
                do { _=try execute(expired,[a.path]);checks["expired_scan_rejected"]=false } catch { checks["expired_scan_rejected"]=true }
                var cancelled=result;cancelled.cancelled=true
                do { _=try execute(cancelled,[a.path]);checks["cancelled_scan_rejected"]=false } catch { checks["cancelled_scan_rejected"]=true }
                let receipt=try execute(result,[a.path])
                checks["only_confirmed_file_moved_to_trash"] = receipt.files.count==1 && !fm.fileExists(atPath:a.path) && fm.fileExists(atPath:b.path)
                checks["receipt_uses_original_path_not_stage"] = receipt.files.first?.originalPath==a.path && receipt.files.first?.trashPath != nil
                checks["important_document_and_database_byte_identical"] = try (try Data(contentsOf:important))==Data("important document".utf8) && (try Data(contentsOf:database))==Data("database bytes".utf8)
                checks["cache_root_retained"] = fm.fileExists(atPath:cache.path)
                checks["successful_cleanup_has_no_staging_or_pending_record"] = try !(try fm.contentsOfDirectory(atPath:cache.path)).contains { $0.hasPrefix(".CherryJunk-") } && (try JunkPendingStore.records(directory:pending)).isEmpty
                let restored=try MaintenanceHistory.restore(receipt,directory:history)
                checks["trash_restore_to_original_position"] = restored.restoredCount==1 && fm.fileExists(atPath:a.path)
                _=try chromium(a.lastPathComponent)
                let beforeChange=scan()
                let changed=try execute(beforeChange,[a.path],before:{ candidate in try Data("replacement important file".utf8).write(to:candidate.url) })
                checks["replacement_between_validation_and_stage_preserved"] = try changed.files.isEmpty && !changed.failures.isEmpty && (try Data(contentsOf:a))==Data("replacement important file".utf8)
                _=try chromium(a.lastPathComponent)
                let activityChange=try execute(scan(),[a.path],after:{ _,_ in throw AnalysisError("模拟清理前软件重新启动") })
                checks["failure_after_staging_rolls_back"] = try activityChange.files.isEmpty && fm.fileExists(atPath:a.path) && (try JunkPendingStore.records(directory:pending)).isEmpty
                _=try chromium(a.lastPathComponent)
                let blocked=try execute(scan(),[a.path],activity:{ JunkActivity(bundleIDs:["com.google.Chrome"]) })
                checks["running_owner_blocks_execution"] = blocked.files.isEmpty && fm.fileExists(atPath:a.path)
                let protected=try execute(scan(),[a.path],protection:{ var value=JunkProtectionSettings();value.paths=[a.path];return value })
                checks["protection_rechecked_during_execution"] = protected.files.isEmpty && fm.fileExists(atPath:a.path)
                let conflict=try execute(scan(),[a.path],after:{ candidate,_ in try Data("new important file".utf8).write(to:candidate.url);throw AnalysisError("模拟同名冲突") })
                let records=try JunkPendingStore.records(directory:pending)
                checks["rollback_conflict_retains_both_files_and_recovery_record"] = try conflict.files.isEmpty && (try Data(contentsOf:a))==Data("new important file".utf8) && records.count==1 && records.first.map { fm.fileExists(atPath:URL(fileURLWithPath:$0.stageDirectory).appendingPathComponent(a.lastPathComponent).path) }==true
                if let original=records.first {
                    var record=JunkPendingRecord(id:original.id,originalPath:original.originalPath,stageDirectory:original.stageDirectory,identity:original.identity,created:Date(timeIntervalSinceNow:-120),pid:2000000,processStarted:nil)
                    record.phase=original.phase;try JunkPendingStore.save(record,directory:pending)
                    do { try JunkPendingStore.restore(record,environment:environment,directory:pending);checks["recovery_never_overwrites_conflict"]=false } catch { checks["recovery_never_overwrites_conflict"] = (try Data(contentsOf:a))==Data("new important file".utf8) }
                    // Remove only the generated conflict to verify recovery after the user resolves a conflict.
                    try fm.removeItem(at:a)
                    try JunkPendingStore.restore(record,environment:environment,directory:pending)
                    checks["interrupted_stage_restores_original_without_overwrite"] = JunkFileIdentity(at:a).map { original.identity.sameContent($0) }==true
                    checks["interrupted_recovery_removes_only_empty_stage_and_intent"] = (try JunkPendingStore.records(directory:pending)).isEmpty && !fm.fileExists(atPath:original.stageDirectory)
                    let unexpected=URL(fileURLWithPath:record.stageDirectory).appendingPathComponent("important-unexpected.txt")
                    try fm.createDirectory(at:unexpected.deletingLastPathComponent(),withIntermediateDirectories:false,attributes:[.posixPermissions:0o700]);try Data("important unexpected file".utf8).write(to:unexpected)
                    try JunkPendingStore.save(record,directory:pending);try JunkPendingStore.restore(record,environment:environment,directory:pending)
                    checks["empty_stage_cleanup_keeps_unexpected_content"] = (try Data(contentsOf:unexpected))==Data("important unexpected file".utf8)
                }
            } catch { errors.append(error.localizedDescription) }
            return try? JSONSerialization.data(withJSONObject:["checks":checks,"errors":errors,"passed":errors.isEmpty && checks.values.allSatisfy{$0},"scope":"Only generated fixture files in an isolated directory were moved to Trash and restored. No user cache was cleaned."],options:[.prettyPrinted,.sortedKeys])
        }.value
        guard let data else { print("JUNK_DIAGNOSTICS_ERROR");return }
        if let path=ProcessInfo.processInfo.environment["MINICARE_JUNK_OUTPUT"] { try? data.write(to:URL(fileURLWithPath:path)) }
        print(String(decoding:data,as:UTF8.self))
    }
}
