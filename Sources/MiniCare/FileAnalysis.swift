import Foundation
import CryptoKit
import Darwin
import CSQLite
import MiniCareCore

struct FileIdentity: Sendable, Equatable {
    let device: Int32
    let inode: UInt64
    let bytes: Int64
    let modifiedSeconds: Int64
    let modifiedNanos: Int64
    let links: UInt16
    var changedSeconds: Int64? = nil
    var changedNanos: Int64? = nil
    init?(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        device = info.st_dev; inode = info.st_ino; bytes = info.st_size
        modifiedSeconds = Int64(info.st_mtimespec.tv_sec); modifiedNanos = Int64(info.st_mtimespec.tv_nsec)
        links = info.st_nlink
        changedSeconds = Int64(info.st_ctimespec.tv_sec); changedNanos = Int64(info.st_ctimespec.tv_nsec)
    }
    func matchesIdentity(_ other: FileIdentity) -> Bool {
        device == other.device && inode == other.inode && bytes == other.bytes && modifiedSeconds == other.modifiedSeconds && modifiedNanos == other.modifiedNanos && links == other.links
    }
    func matches(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_dev == device && info.st_ino == inode && info.st_size == bytes && Int64(info.st_mtimespec.tv_sec) == modifiedSeconds && Int64(info.st_mtimespec.tv_nsec) == modifiedNanos && (changedSeconds == nil || changedSeconds == Int64(info.st_ctimespec.tv_sec) && changedNanos == Int64(info.st_ctimespec.tv_nsec))
    }
}

struct AnalysisFile: Identifiable, Sendable {
    var id: String { url.path }
    let url: URL
    let identity: FileIdentity
    var name: String { url.lastPathComponent }
    var modified: Date { Date(timeIntervalSince1970: Double(identity.modifiedSeconds)) }
}

struct FileGroup: Identifiable, Sendable {
    let id: String
    let files: [AnalysisFile]
    let evidence: String
}

enum AnalysisMode: String, CaseIterable, Identifiable {
    case large = "大文件", old = "旧文件", duplicates = "重复文件", photos = "相似照片"
    var id: String { rawValue }
}

struct AnalysisResult: Sendable {
    var files: [AnalysisFile] = []
    var groups: [FileGroup] = []
    var visited = 0
    var skipped = 0
    var cancelled = false
    var limited = false
    var root: URL
    var nextPhotoPage: String?
    var photoOverlap: [AnalysisFile] = []
}

final class ScanProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var value = "准备扫描…"
    func set(_ value: String) { lock.lock(); self.value = value; lock.unlock() }
    func get() -> String { lock.lock(); defer { lock.unlock() }; return value }
}

enum FileAnalysis {
    // The head and tail cover the whole file up to this size, in byte order.
    private static let sampleBytes = 65_536
    private static let completeSampleLimit = Int64(sampleBytes * 2)
    static func validateRemoval(_ file: AnalysisFile, result: AnalysisResult, selected: Set<String>, mode: AnalysisMode, keeperCache: inout [String: FileIdentity]) throws {
        let url = file.url.standardizedFileURL
        let root = result.root.resolvingSymlinksInPath().standardizedFileURL
        let prefix = root.path == "/" ? "/" : root.path + "/"
        guard url.path.hasPrefix(prefix), url.path != root.path,
              url.path == url.resolvingSymlinksInPath().standardizedFileURL.path,
              FileIdentity(url) == file.identity else { throw AnalysisError("文件或目录已变化，请重新扫描。") }
        if mode == .duplicates || mode == .photos {
            guard let group = result.groups.first(where: { $0.files.contains(where: { $0.id == file.id }) }),
                  let keeper = group.files.first(where: { !selected.contains($0.id) }),
                  keeper.url.path == keeper.url.resolvingSymlinksInPath().standardizedFileURL.path,
                  FileIdentity(keeper.url) == keeper.identity else { throw AnalysisError("保留文件不可用，请重新扫描。") }
            if mode == .duplicates {
                guard try digest(file) == group.id else { throw AnalysisError("内容已变化，取消此项操作。") }
                guard let current = FileIdentity(keeper.url), current.matchesIdentity(keeper.identity) else { throw AnalysisError("保留文件已变化。") }
                if keeperCache[keeper.id] != current {
                    guard try digest(keeper) == group.id else { throw AnalysisError("保留文件内容已变化。") }
                    keeperCache[keeper.id] = current
                }
            }
        }
    }

    static func validateRemoval(_ file: AnalysisFile, result: AnalysisResult, selected: Set<String>, mode: AnalysisMode) throws {
        var cache: [String: FileIdentity] = [:]
        try validateRemoval(file, result: result, selected: selected, mode: mode, keeperCache: &cache)
    }

    static func walk(_ root: URL, progress: ScanProgress, visit: (AnalysisFile) throws -> Void) throws -> (Int, Int) {
        let root = root.resolvingSymlinksInPath().standardizedFileURL
        var base = stat()
        guard stat(root.path, &base) == 0, base.st_mode & S_IFMT == S_IFDIR else { throw AnalysisError("扫描目录不可访问。") }
        var skipped = 0, count = 0
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey], options: [.skipsPackageDescendants], errorHandler: { _, _ in skipped += 1; return true }) else { throw AnalysisError("无法遍历这个目录。") }
        for case let rawURL as URL in walker {
            try Task.checkCancellation()
            try autoreleasepool {
                let url = rawURL.standardizedFileURL
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey])
                if values?.isSymbolicLink == true { return }
                if values?.isDirectory == true {
                    var info = stat()
                    if lstat(url.path, &info) != 0 || info.st_dev != base.st_dev || values?.isPackage == true { walker.skipDescendants() }
                    return
                }
                guard let identity = FileIdentity(url), identity.device == base.st_dev else { skipped += 1; return }
                count += 1
                if count % 250 == 0 { progress.set("已检查 \(count.formatted()) 个文件") }
                try visit(AnalysisFile(url: url, identity: identity))
            }
        }
        return (count, skipped)
    }

    static func largeOrOld(_ root: URL, mode: AnalysisMode, minimumBytes: Int64, olderThanDays: Int, progress: ScanProgress) throws -> AnalysisResult {
        var result = AnalysisResult(root: root)
        let cutoff = Date().addingTimeInterval(-Double(olderThanDays) * 86400)
        var largest = BoundedTopK<AnalysisFile>(limit: 500) {
            if mode == .old, $0.modified != $1.modified { return $0.modified < $1.modified }
            return $0.identity.bytes == $1.identity.bytes ? $0.url.path < $1.url.path : $0.identity.bytes > $1.identity.bytes
        }
        var matches = 0
        do {
            let stats = try walk(root, progress: progress) { file in
                result.visited += 1
                guard file.identity.bytes >= minimumBytes, mode != .old || file.modified < cutoff else { return }
                matches += 1; largest.insert(file)
                if matches > 500 { result.limited = true }
            }
            result.visited = stats.0; result.skipped = stats.1
        } catch is CancellationError { result.cancelled = true }
        result.files = largest.sorted()
        return result
    }

    static func digest(_ file: AnalysisFile, partial: Bool = false) throws -> String {
        var buffer = [UInt8](repeating: 0, count: partial ? sampleBytes : 1024 * 1024)
        return try digest(file, partial: partial, buffer: &buffer)
    }
    private static func digest(_ file: AnalysisFile, partial: Bool, buffer: inout [UInt8]) throws -> String {
        try Task.checkCancellation()
        guard file.url.standardizedFileURL.path == file.url.resolvingSymlinksInPath().standardizedFileURL.path else { throw AnalysisError("文件路径包含链接。") }
        let descriptor = open(file.url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw AnalysisError("文件无法读取。") }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, file.identity.matches(info) else { throw AnalysisError("文件已发生变化。") }
        _ = fcntl(descriptor, F_NOCACHE, 1)
        var hash = SHA256()
        var total: Int64 = 0
        while !partial {
            try Task.checkCancellation()
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 { if errno == EINTR { continue }; throw AnalysisError("文件读取失败。") }
            buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(count))) }
            total += Int64(count)
        }
        if partial {
            let headEnd = min(file.identity.bytes, Int64(sampleBytes))
            let tailStart = max(headEnd, file.identity.bytes - Int64(sampleBytes))
            // pread + exact ranges handles short reads/EINTR without skipping bytes.
            // Files <= 128 KiB produce their complete SHA-256 in this pass.
            for range in [Int64(0)..<headEnd, tailStart..<file.identity.bytes] {
                var offset = range.lowerBound
                while offset < range.upperBound {
                    try Task.checkCancellation()
                    let requested = min(buffer.count, Int(range.upperBound - offset))
                    let count = Darwin.pread(descriptor, &buffer, requested, off_t(offset))
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { throw AnalysisError("文件读取失败或内容已变化。") }
                    buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(count))) }
                    offset += Int64(count)
                }
            }
        }
        guard (partial || total == file.identity.bytes), fstat(descriptor, &info) == 0, file.identity.matches(info), FileIdentity(file.url) == file.identity else { throw AnalysisError("扫描时文件已变化，已跳过。") }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func duplicates(_ root: URL, progress: ScanProgress) throws -> AnalysisResult {
        let catalog = try FileCatalog()
        var result = AnalysisResult(root: root)
        do {
            try catalog.exec("BEGIN")
            let insert = try catalog.prepare("INSERT OR IGNORE INTO files(path,bytes,device,inode,seconds,nanos,links,changedSeconds,changedNanos) VALUES(?,?,?,?,?,?,?,?,?)")
            let stats = try walk(root, progress: progress) { file in
                result.visited += 1
                guard file.identity.bytes > 0 else { return }
                try insert.bind(file); try insert.run(); insert.reset()
            }
            result.visited = stats.0; result.skipped = stats.1
            try catalog.exec("COMMIT; CREATE INDEX file_sizes ON files(bytes)")
            progress.set("按文件大小筛选，计算首尾摘要…")
            let candidates = try catalog.prepare("SELECT path,bytes,device,inode,seconds,nanos,links,changedSeconds,changedNanos FROM files WHERE bytes IN (SELECT bytes FROM files GROUP BY bytes HAVING count(*)>1)")
            let update = try catalog.prepare("UPDATE files SET partial=?, digest=? WHERE path=?")
            var hashes = 0
            var partialBuffer = [UInt8](repeating: 0, count: sampleBytes)
            try catalog.exec("BEGIN")
            while try candidates.step() {
                try Task.checkCancellation()
                let file = candidates.file()
                do {
                    let partial = try digest(file, partial: true, buffer: &partialBuffer)
                    try update.text(1, partial); try update.text(2, ""); try update.text(3, file.url.path); try update.run(); update.reset()
                } catch is CancellationError { throw CancellationError() }
                catch { result.skipped += 1 }
                hashes += 1
                if hashes % 100 == 0 { progress.set("已计算 \(hashes.formatted()) 个候选文件的首尾摘要") }
            }
            try catalog.exec("COMMIT")
            try catalog.exec("CREATE INDEX file_partials ON files(bytes,partial)")
            // Promote only matching small samples: unique files need no full
            // digest/index storage. Their sample already covered every byte.
            try catalog.exec("UPDATE files SET digest=partial WHERE bytes<=\(completeSampleLimit) AND partial<>'' AND (bytes,partial) IN (SELECT bytes,partial FROM files WHERE bytes<=\(completeSampleLimit) AND partial<>'' GROUP BY bytes,partial HAVING count(*)>1)")
            let full = try catalog.prepare("SELECT path,bytes,device,inode,seconds,nanos,links,changedSeconds,changedNanos FROM files WHERE bytes>\(completeSampleLimit) AND partial<>'' AND (bytes,partial) IN (SELECT bytes,partial FROM files WHERE bytes>\(completeSampleLimit) AND partial<>'' GROUP BY bytes,partial HAVING count(*)>1)")
            let updateFull = try catalog.prepare("UPDATE files SET digest=? WHERE path=?")
            hashes = 0
            var fullBuffer = [UInt8](repeating: 0, count: 1024 * 1024)
            try catalog.exec("BEGIN")
            while try full.step() {
                try Task.checkCancellation()
                let file = full.file()
                progress.set("完整校验：\(file.name) · \(Format.bytes(file.identity.bytes))")
                do {
                    let hash = try digest(file, partial: false, buffer: &fullBuffer)
                    try updateFull.text(1, hash); try updateFull.text(2, file.url.path); try updateFull.run(); updateFull.reset()
                } catch is CancellationError { throw CancellationError() }
                catch { result.skipped += 1 }
                hashes += 1
            }
            try catalog.exec("COMMIT")
            try catalog.exec("CREATE INDEX file_digests ON files(digest)")
            let groups = try catalog.prepare("SELECT digest FROM files WHERE digest<>'' GROUP BY bytes,digest HAVING count(*)>1 ORDER BY bytes*(count(*)-1) DESC LIMIT 151")
            while try groups.step() {
                try Task.checkCancellation()
                if result.groups.count == 150 { result.limited = true; break }
                let hash = groups.string(0)
                let matches = try catalog.prepare("SELECT path,bytes,device,inode,seconds,nanos,links,changedSeconds,changedNanos FROM files WHERE digest=? ORDER BY path LIMIT 101")
                try matches.text(1, hash)
                var files: [AnalysisFile] = []
                while try matches.step() {
                    if files.count == 100 { result.limited = true; break }
                    files.append(matches.file())
                }
                if files.count > 1 { result.groups.append(FileGroup(id: hash, files: files, evidence: "SHA-256 完整内容校验一致")) }
            }
        } catch is CancellationError { result.cancelled = true }
        return result
    }
}

struct AnalysisError: LocalizedError {
    let text: String
    init(_ text: String) { self.text = text }
    var errorDescription: String? { text }
}

private final class FileCatalog {
    private var db: OpaquePointer?
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("MiniCare-index-\(UUID().uuidString).sqlite")
    init() throws {
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_PRIVATECACHE, nil) == SQLITE_OK else { throw AnalysisError("无法创建临时文件索引。") }
        chmod(url.path, 0o600)
        sqlite3_progress_handler(db, 1000, { _ in Task.isCancelled ? 1 : 0 }, nil)
        try exec("PRAGMA cache_size=-2048; PRAGMA temp_store=FILE; PRAGMA max_page_count=262144; PRAGMA journal_mode=OFF; PRAGMA synchronous=OFF; PRAGMA mmap_size=0; CREATE TABLE files(path TEXT PRIMARY KEY, bytes INTEGER, device INTEGER, inode INTEGER, seconds INTEGER, nanos INTEGER, links INTEGER, changedSeconds INTEGER, changedNanos INTEGER, partial TEXT DEFAULT '', digest TEXT DEFAULT '', UNIQUE(device,inode))")
    }
    deinit { sqlite3_close(db); try? FileManager.default.removeItem(at: url) }
    func exec(_ sql: String) throws {
        let status = sqlite3_exec(db, sql, nil, nil, nil)
        if status == SQLITE_INTERRUPT { throw CancellationError() }
        guard status == SQLITE_OK else { throw AnalysisError("临时索引操作失败，可能达到 1 GiB 索引上限或磁盘空间不足。") }
    }
    func prepare(_ sql: String) throws -> CatalogStatement { try CatalogStatement(db: db, sql: sql) }
}

private final class CatalogStatement {
    private var statement: OpaquePointer?
    init(db: OpaquePointer?, sql: String) throws {
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw AnalysisError("无法准备索引查询。") }
    }
    deinit { sqlite3_finalize(statement) }
    func text(_ index: Int32, _ text: String) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(statement, index, text, -1, transient) == SQLITE_OK else { throw AnalysisError("索引参数绑定失败。") }
    }
    func bind(_ file: AnalysisFile) throws {
        try text(1, file.url.path)
        for (offset, value) in [file.identity.bytes, Int64(file.identity.device), Int64(bitPattern: file.identity.inode), file.identity.modifiedSeconds, file.identity.modifiedNanos, Int64(file.identity.links), file.identity.changedSeconds ?? 0, file.identity.changedNanos ?? 0].enumerated() {
            guard sqlite3_bind_int64(statement, Int32(offset + 2), value) == SQLITE_OK else { throw AnalysisError("索引参数绑定失败。") }
        }
    }
    func step() throws -> Bool {
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        case SQLITE_INTERRUPT: throw CancellationError()
        default: throw AnalysisError("文件索引查询失败。")
        }
    }
    func run() throws { _ = try step() }
    func reset() { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
    func string(_ column: Int32) -> String { sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "" }
    func file() -> AnalysisFile {
        let url = URL(fileURLWithPath: string(0))
        let identity = FileIdentity(device: Int32(sqlite3_column_int64(statement, 2)), inode: UInt64(bitPattern: sqlite3_column_int64(statement, 3)), bytes: sqlite3_column_int64(statement, 1), modifiedSeconds: sqlite3_column_int64(statement, 4), modifiedNanos: sqlite3_column_int64(statement, 5), links: UInt16(sqlite3_column_int64(statement, 6)), changedSeconds: sqlite3_column_int64(statement, 7), changedNanos: sqlite3_column_int64(statement, 8))
        return AnalysisFile(url: url, identity: identity)
    }
}

extension FileIdentity {
    init(device: Int32, inode: UInt64, bytes: Int64, modifiedSeconds: Int64, modifiedNanos: Int64, links: UInt16, changedSeconds: Int64? = nil, changedNanos: Int64? = nil) {
        self.device = device; self.inode = inode; self.bytes = bytes; self.modifiedSeconds = modifiedSeconds; self.modifiedNanos = modifiedNanos; self.links = links
        self.changedSeconds = changedSeconds; self.changedNanos = changedNanos
    }
}
