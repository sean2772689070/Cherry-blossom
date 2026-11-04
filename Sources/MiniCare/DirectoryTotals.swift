import Foundation
import CSQLite
import MiniCareCore

/// Exact aggregation spills to a disposable index instead of retaining one URL per directory.
final class DirectoryTotals {
    private var pending: [String: Int64] = [:]
    private var db: OpaquePointer?
    private var update: OpaquePointer?
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent("MiniCare-space-\(UUID().uuidString).sqlite")
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private(set) var count = 0
    deinit {
        sqlite3_finalize(update); sqlite3_close(db)
        try? FileManager.default.removeItem(at: file)
    }
    func add(_ path: String, bytes: Int64) throws {
        pending[path, default: 0] += bytes
        if pending.count >= 512 { try flush() }
    }
    private func flush() throws {
        try Task.checkCancellation()
        guard !pending.isEmpty else { return }
        if db == nil {
            guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_PRIVATECACHE, nil) == SQLITE_OK else { throw AnalysisError("无法创建目录统计索引。") }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            sqlite3_progress_handler(db, 1000, { _ in Task.isCancelled ? 1 : 0 }, nil)
            try exec("PRAGMA journal_mode=OFF; PRAGMA synchronous=OFF; PRAGMA cache_size=-512; PRAGMA mmap_size=0; PRAGMA temp_store=FILE; PRAGMA max_page_count=65536; CREATE TABLE folders(path TEXT PRIMARY KEY,bytes INTEGER NOT NULL)")
            guard sqlite3_prepare_v2(db, "INSERT INTO folders VALUES(?,?) ON CONFLICT(path) DO UPDATE SET bytes=bytes+excluded.bytes", -1, &update, nil) == SQLITE_OK else { throw AnalysisError("无法准备目录统计。") }
        }
        try exec("BEGIN")
        for (path, bytes) in pending {
            try Task.checkCancellation()
            sqlite3_bind_text(update, 1, path, -1, transient); sqlite3_bind_int64(update, 2, bytes)
            let status = sqlite3_step(update)
            if status == SQLITE_INTERRUPT { throw CancellationError() }
            guard status == SQLITE_DONE else { throw AnalysisError("目录统计索引写入失败，请检查剩余空间。") }
            sqlite3_reset(update); sqlite3_clear_bindings(update)
        }
        try exec("COMMIT"); pending.removeAll(keepingCapacity: true)
    }
    private func exec(_ sql: String) throws {
        let status = sqlite3_exec(db, sql, nil, nil, nil)
        if status == SQLITE_INTERRUPT { throw CancellationError() }
        guard status == SQLITE_OK else { throw AnalysisError("目录统计索引不可用。") }
    }
    func largest(limit: Int = 100) throws -> [FileEntry] {
        try Task.checkCancellation()
        if db == nil {
            count = pending.count
            var top = BoundedTopK<FileEntry>(limit: limit) { $0.size == $1.size ? $0.url.path < $1.url.path : $0.size > $1.size }
            for (path, bytes) in pending { top.insert(FileEntry(url: URL(fileURLWithPath: path), size: bytes)) }
            return top.sorted()
        }
        try flush()
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT path,bytes,(SELECT count(*) FROM folders) FROM folders ORDER BY bytes DESC,path LIMIT ?", -1, &query, nil) == SQLITE_OK else { throw AnalysisError("无法读取目录统计。") }
        defer { sqlite3_finalize(query) }; sqlite3_bind_int(query, 1, Int32(limit))
        var result: [FileEntry] = []
        var status = sqlite3_step(query)
        while status == SQLITE_ROW {
            try Task.checkCancellation()
            count = Int(sqlite3_column_int64(query, 2))
            if let path = sqlite3_column_text(query, 0) { result.append(FileEntry(url: URL(fileURLWithPath: String(cString: path)), size: sqlite3_column_int64(query, 1))) }
            status = sqlite3_step(query)
        }
        if status == SQLITE_INTERRUPT { throw CancellationError() }
        guard status == SQLITE_DONE else { throw AnalysisError("目录统计读取失败，结果不完整。") }
        return result
    }
}
