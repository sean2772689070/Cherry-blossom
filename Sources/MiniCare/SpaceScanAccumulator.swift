import Foundation
import Darwin
import MiniCareCore
import CNativeSensors

/// One instance belongs to one synchronous walk; C borrows it for that call only.
final class SpaceScanAccumulator {
    var result = SpaceResult()
    let includeDetails: Bool
    let progress: ScanProgress?
    private let folders = DirectoryTotals()
    private var largest = BoundedTopK<FileEntry>(limit: 100) { $0.size == $1.size ? $0.url.path < $1.url.path : $0.size > $1.size }
    private var lastTop: (UInt64, String)?
    init(includeDetails: Bool, progress: ScanProgress?) { self.includeDetails = includeDetails; self.progress = progress }
    func accept(_ entry: MCFileWalkEntry) -> Bool {
        if Task.isCancelled { result.cancelled = true; return false }
        guard let path = entry.path else { return true }
        if entry.error != 0 {
            result.skipped += 1
            if result.issues.count < 8 { result.issues.append(String(cString: path) + "：" + String(cString: strerror(entry.error))) }
            return true
        }
        guard entry.regular != 0 else { return true }
        let size = max(0, entry.allocated_bytes)
        guard result.total <= Int64.max - size else { result.issues.append("统计总量超过支持范围，已停止"); result.cancelled = true; return false }
        result.total += size; result.count += 1
        if includeDetails {
            let preferred = largest.count < 100 || largest.worst.map { worst in
                size > worst.size || size == worst.size && worst.url.path.withCString { strcmp(path, $0) < 0 }
            } == true
            if preferred { largest.insert(FileEntry(url: URL(fileURLWithPath: String(cString: path)), size: size)) }
            if entry.top_length > 0 {
                let top: String
                if let cached = lastTop, cached.0 == entry.top_inode { top = cached.1 }
                else {
                    top = String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(path).assumingMemoryBound(to: UInt8.self), count: Int(entry.top_length)), as: UTF8.self)
                    lastTop = (entry.top_inode, top)
                }
                do { try folders.add(top, bytes: size) }
                catch { result.cancelled = true; result.skipped += 1; result.issues.append(error.localizedDescription); return false }
            }
        }
        if result.count % 250 == 0 { progress?.set("已读取 \(result.count.formatted()) 个文件 · 分配空间 \(Format.bytes(result.total)) · 无法读取 \(result.skipped) 项") }
        return true
    }
    func finish(status: Int32) -> SpaceResult {
        if status < 0 { result.skipped += 1; result.issues.append("目录无法打开：" + String(cString: strerror(errno))) }
        if status == 1 && Task.isCancelled { result.cancelled = true }
        if includeDetails {
            result.files = largest.sorted()
            do { result.folders = try folders.largest(); result.folderCount = folders.count }
            catch { if Task.isCancelled { result.cancelled = true } else { result.skipped += 1; result.issues.append(error.localizedDescription) } }
        }
        return result
    }
}
