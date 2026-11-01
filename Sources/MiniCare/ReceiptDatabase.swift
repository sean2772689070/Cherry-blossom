import Foundation
import CSQLite

/// Serialized FULL-synchronous transactions. File moves remain a separate resource;
/// pendingPath is committed before the move and reconciled after interruption.
final class ReceiptDatabase: @unchecked Sendable {
    static let shared = ReceiptDatabase()
    private let lock = NSLock()
    private var connections: [String: OpaquePointer] = [:]
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private func database(_ directory: URL) throws -> OpaquePointer {
        if let db = connections[directory.path] { return db }
        try MaintenanceHistory.ensureRoot(directory)
        let file = directory.appendingPathComponent("receipts.sqlite")
        if let identity = MaintenanceIdentity(file), identity.isLink { throw AnalysisError("记录数据库不能为链接。") }
        var pointer: OpaquePointer?
        guard sqlite3_open_v2(file.path, &pointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let db = pointer else {
            if let pointer { sqlite3_close(pointer) }; throw AnalysisError("无法打开操作记录。")
        }
        do {
            try exec(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA cache_size=-512; PRAGMA mmap_size=0; PRAGMA busy_timeout=3000; CREATE TABLE IF NOT EXISTS receipts(id TEXT PRIMARY KEY,date REAL,meta BLOB,plan BLOB,files INTEGER NOT NULL DEFAULT 0,restored INTEGER NOT NULL DEFAULT 0,recoverable INTEGER NOT NULL DEFAULT 0); CREATE TABLE IF NOT EXISTS entries(receipt TEXT,ordinal INTEGER,data BLOB,restored INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(receipt,ordinal)); CREATE INDEX IF NOT EXISTS receipt_dates ON receipts(date DESC)")
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            if connections.count >= 4, let key = connections.keys.first, let old = connections.removeValue(forKey: key) { sqlite3_close(old) }
            connections[directory.path] = db; return db
        } catch { sqlite3_close(db); throw error }
    }
    private func exec(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw AnalysisError("操作记录事务失败，请检查磁盘空间和权限。") }
    }
    private func statement(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var value: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &value, nil) == SQLITE_OK, let value else { throw AnalysisError("无法读取操作记录索引。") }; return value
    }
    private func row(_ query: OpaquePointer) throws -> Bool {
        switch sqlite3_step(query) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw AnalysisError("操作记录读取失败，可能是数据损坏、磁盘不可用或事务被中断。")
        }
    }
    private func text(_ s: OpaquePointer, _ i: Int32, _ value: String) { _ = sqlite3_bind_text(s, i, value, -1, transient) }
    private func blob(_ s: OpaquePointer, _ i: Int32, _ data: Data) { data.withUnsafeBytes { _ = sqlite3_bind_blob(s, i, $0.baseAddress, Int32($0.count), transient) } }
    private func data(_ s: OpaquePointer, _ i: Int32) -> Data {
        let count = Int(sqlite3_column_bytes(s, i)); guard count > 0, let bytes = sqlite3_column_blob(s, i) else { return Data() }; return Data(bytes: bytes, count: count)
    }
    func save(_ receipt: RemovalReceipt, directory: URL, restoredIndex: Int? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        let db = try database(directory), id = receipt.id.uuidString
        try exec(db, "BEGIN IMMEDIATE")
        do {
            let query = try statement(db, "SELECT files FROM receipts WHERE id=?")
            text(query, 1, id); let exists = try row(query)
            let previous = exists ? Int(sqlite3_column_int64(query, 0)) : 0; sqlite3_finalize(query)
            guard !receipt.isSummary, receipt.files.count >= previous else { throw AnalysisError("不能以摘要覆盖操作明细。") }
            if !exists {
                let insert = try statement(db, "INSERT INTO receipts(id,date,plan) VALUES(?,?,?)"); defer { sqlite3_finalize(insert) }
                text(insert, 1, id); sqlite3_bind_double(insert, 2, receipt.date.timeIntervalSince1970)
                blob(insert, 3, try JSONEncoder().encode(receipt.plannedPaths ?? []))
                guard sqlite3_step(insert) == SQLITE_DONE else { throw AnalysisError("无法创建操作记录。") }
            }
            var recoverableAdded = 0, restoredAdded = 0
            if previous < receipt.files.count {
                let insert = try statement(db, "INSERT INTO entries(receipt,ordinal,data,restored) VALUES(?,?,?,?)"); defer { sqlite3_finalize(insert) }
                for index in previous..<receipt.files.count {
                    let file = receipt.files[index]
                    text(insert, 1, id); sqlite3_bind_int64(insert, 2, Int64(index)); blob(insert, 3, try JSONEncoder().encode(file)); sqlite3_bind_int(insert, 4, file.restored ? 1 : 0)
                    guard sqlite3_step(insert) == SQLITE_DONE else { throw AnalysisError("无法保存文件回执。") }
                    if file.restored { restoredAdded += 1 } else if file.trashPath != nil { recoverableAdded += 1 }
                    sqlite3_reset(insert); sqlite3_clear_bindings(insert)
                }
            }
            if let index = restoredIndex, receipt.files.indices.contains(index) {
                let update = try statement(db, "UPDATE entries SET restored=1 WHERE receipt=? AND ordinal=? AND restored=0"); defer { sqlite3_finalize(update) }
                text(update, 1, id); sqlite3_bind_int64(update, 2, Int64(index))
                guard sqlite3_step(update) == SQLITE_DONE else { throw AnalysisError("无法记录恢复结果。") }
                if sqlite3_changes(db) == 1 { restoredAdded += 1; if receipt.files[index].trashPath != nil { recoverableAdded -= 1 } }
            }
            var meta = receipt; meta.files = []; meta.plannedPaths = nil; meta.totalFiles = nil; meta.totalRestored = nil; meta.totalRecoverable = nil
            let update = try statement(db, "UPDATE receipts SET meta=?,files=?,restored=restored+?,recoverable=recoverable+? WHERE id=?"); defer { sqlite3_finalize(update) }
            blob(update, 1, try JSONEncoder().encode(meta)); sqlite3_bind_int64(update, 2, Int64(receipt.files.count)); sqlite3_bind_int(update, 3, Int32(restoredAdded)); sqlite3_bind_int(update, 4, Int32(recoverableAdded)); text(update, 5, id)
            guard sqlite3_step(update) == SQLITE_DONE else { throw AnalysisError("无法提交操作记录。") }
            try exec(db, "COMMIT")
        } catch { try? exec(db, "ROLLBACK"); throw error }
    }
    func load(directory: URL, offset: Int = 0, limit: Int = 30, id: UUID? = nil, fileLimit: Int = 0, search: String = "") throws -> [RemovalReceipt] {
        lock.lock(); defer { lock.unlock() }
        let db = try database(directory)
        let sql = id == nil ? "SELECT id,meta,files,restored,recoverable FROM receipts WHERE (?='' OR instr(lower(CAST(meta AS TEXT)),lower(?))>0) ORDER BY date DESC,id LIMIT ? OFFSET ?" : "SELECT id,meta,files,restored,recoverable FROM receipts WHERE id=?"
        let query = try statement(db, sql); defer { sqlite3_finalize(query) }
        if let id { text(query, 1, id.uuidString) } else { text(query, 1, search); text(query, 2, search); sqlite3_bind_int(query, 3, Int32(min(200, max(1, limit)))); sqlite3_bind_int64(query, 4, Int64(max(0, offset))) }
        var result: [RemovalReceipt] = []
        while try row(query) {
            var receipt = try JSONDecoder().decode(RemovalReceipt.self, from: data(query, 1))
            receipt.totalFiles = Int(sqlite3_column_int64(query, 2)); receipt.totalRestored = Int(sqlite3_column_int64(query, 3)); receipt.totalRecoverable = Int(sqlite3_column_int64(query, 4))
            if fileLimit > 0 {
                let files = try statement(db, "SELECT data,restored FROM entries WHERE receipt=? ORDER BY ordinal LIMIT ?"); defer { sqlite3_finalize(files) }
                text(files, 1, receipt.id.uuidString); sqlite3_bind_int64(files, 2, Int64(fileLimit))
                while try row(files) {
                    var file = try JSONDecoder().decode(TrashedEntry.self, from: data(files, 0)); file.restored = sqlite3_column_int(files, 1) != 0; receipt.files.append(file)
                }
                if receipt.files.count == receipt.totalFiles { receipt.totalFiles = nil; receipt.totalRestored = nil; receipt.totalRecoverable = nil }
            }
            result.append(receipt)
        }
        return result
    }
    func entries(_ id: UUID, directory: URL, offset: Int, limit: Int = 200) throws -> [(Int, TrashedEntry)] {
        lock.lock(); defer { lock.unlock() }
        let db = try database(directory)
        let query = try statement(db, "SELECT ordinal,data,restored FROM entries WHERE receipt=? ORDER BY ordinal LIMIT ? OFFSET ?")
        defer { sqlite3_finalize(query) }
        text(query, 1, id.uuidString); sqlite3_bind_int(query, 2, Int32(min(200, max(1, limit)))); sqlite3_bind_int64(query, 3, Int64(offset))
        var result: [(Int, TrashedEntry)] = []
        while try row(query) {
            var file = try JSONDecoder().decode(TrashedEntry.self, from: data(query, 1)); file.restored = sqlite3_column_int(query, 2) != 0
            result.append((Int(sqlite3_column_int64(query, 0)), file))
        }
        return result
    }
    /// Update recovery intent/result without loading or rewriting the file array.
    func recoveryState(_ receipt: RemovalReceipt, directory: URL, restoredIndex: Int? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        let db = try database(directory)
        try exec(db, "BEGIN IMMEDIATE")
        do {
            var changed = 0
            if let index = restoredIndex {
                let entry = try statement(db, "UPDATE entries SET restored=1 WHERE receipt=? AND ordinal=? AND restored=0")
                defer { sqlite3_finalize(entry) }; text(entry, 1, receipt.id.uuidString); sqlite3_bind_int64(entry, 2, Int64(index))
                guard sqlite3_step(entry) == SQLITE_DONE else { throw AnalysisError("无法保存单项恢复状态。") }
                changed = Int(sqlite3_changes(db))
            }
            var meta = receipt; meta.files = []; meta.plannedPaths = nil; meta.totalFiles = nil; meta.totalRestored = nil; meta.totalRecoverable = nil
            let update = try statement(db, "UPDATE receipts SET meta=?,restored=restored+?,recoverable=max(0,recoverable-?) WHERE id=?")
            defer { sqlite3_finalize(update) }; blob(update, 1, try JSONEncoder().encode(meta)); sqlite3_bind_int(update, 2, Int32(changed)); sqlite3_bind_int(update, 3, Int32(changed)); text(update, 4, receipt.id.uuidString)
            guard sqlite3_step(update) == SQLITE_DONE else { throw AnalysisError("无法保存恢复记录。") }
            try exec(db, "COMMIT")
        } catch { try? exec(db, "ROLLBACK"); throw error }
    }

}
