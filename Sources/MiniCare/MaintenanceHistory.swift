import Foundation
import Darwin
import MiniCareCore

/// A small journal exists only for operations the user confirms. Loading is bounded;
/// file-level receipts survive partial failures and can be restored independently.
private final class MigrationIssueStore: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: [String]] = [:]
    func set(_ issues: [String], for key: String) { lock.lock(); defer { lock.unlock() }; if values.count > 8 { values.removeAll() }; values[key] = issues }
    func get(_ key: String) -> [String] { lock.lock(); defer { lock.unlock() }; return values[key] ?? [] }
}
enum MaintenanceHistory {
    private static let migrationIssues = MigrationIssueStore()
    static func issues(directory: URL = root) -> [String] { migrationIssues.get(directory.path) }
    static var root: URL { FileServices.home.appendingPathComponent("Library/Application Support/MiniCare/RemovalHistory") }
    static func ensureRoot(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard directory.standardizedFileURL.path == directory.resolvingSymlinksInPath().standardizedFileURL.path else { throw AnalysisError("操作记录目录不可为符号链接。") }
    }
    static func save(_ receipt: RemovalReceipt, directory: URL = root, restoredIndex: Int? = nil) throws {
        try ReceiptDatabase.shared.save(receipt, directory: directory, restoredIndex: restoredIndex)
    }
    @discardableResult
    static func moveToTrash(_ url: URL, kind: MaintenanceKind = .cache, receipt: inout RemovalReceipt, directory: URL = root, originalURL: URL? = nil) throws -> TrashedEntry {
        guard let identity = MaintenanceIdentity(url) else { throw AnalysisError("待处理文件已变化。") }
        receipt.pendingPath = (originalURL ?? url).path
        try save(receipt, directory: directory)
        var destination: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
        receipt.files.append(TrashedEntry(originalPath: (originalURL ?? url).path, trashPath: destination?.path, identity: destination.flatMap { MaintenanceIdentity($0 as URL) } ?? identity, kind: kind, agentLabel: nil))
        receipt.pendingPath = nil
        try save(receipt, directory: directory)
        return receipt.files[receipt.files.count - 1]
    }
    static func migrateLegacy(directory: URL) throws {
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        var issues: [String] = []
        defer { migrationIssues.set(issues, for: directory.path) }
        for url in urls where url.pathExtension == "json" {
            guard let stamp = MaintenanceIdentity(url), !stamp.isLink, stamp.bytes <= 64_000_000,
                  let data = try? MiniCareCore.ConfigurationFile.read(url, limit: 64_000_000), let receipt = try? JSONDecoder().decode(RemovalReceipt.self, from: data) else {
                if issues.count < 20 { issues.append("旧记录 " + url.lastPathComponent + " 无法导入（格式、大小或权限异常），原文件已保留供核对。") }; continue
            }
            if (try ReceiptDatabase.shared.load(directory: directory, id: receipt.id)).isEmpty { try save(receipt, directory: directory) }
            // Keep the original bytes as a rollback backup, outside the load path.
            let backup = directory.appendingPathComponent("Legacy")
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let destination = backup.appendingPathComponent(url.lastPathComponent)
            if !FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.moveItem(at: url, to: destination) }
        }
    }
    static func summaries(directory: URL = root, offset: Int = 0, search: String = "") throws -> [RemovalReceipt] {
        try ensureRoot(directory); try migrateLegacy(directory: directory)
        return try ReceiptDatabase.shared.load(directory: directory, offset: offset, search: search)
    }
    static func detail(_ id: UUID, directory: URL = root, limit: Int = 200) throws -> RemovalReceipt? {
        try ReceiptDatabase.shared.load(directory: directory, id: id, fileLimit: limit).first
    }
    static func load(directory: URL = root) -> [RemovalReceipt] {
        do {
            try ensureRoot(directory); try migrateLegacy(directory: directory)
            return try ReceiptDatabase.shared.load(directory: directory, limit: 30, fileLimit: 1000000)
        } catch { NSLog("History load: %@", error.localizedDescription); return [] }
    }
    static func isTrash(_ url: URL) -> Bool {
        let path = url.standardizedFileURL
        guard path.path == path.resolvingSymlinksInPath().standardizedFileURL.path else { return false }
        let userTrash = FileServices.home.appendingPathComponent(".Trash").path
        if path.path.hasPrefix(userTrash + "/") { return true }
        let parts = path.pathComponents
        return parts.count >= 6 && parts[1] == "Volumes" && parts[3] == ".Trashes" && parts[4] == String(getuid())
    }
    static func validateRestore(_ item: TrashedEntry) throws -> (URL, URL) {
        guard let trash = item.trashPath else { throw AnalysisError("该条目没有可用的废纸篓位置。") }
        let source = URL(fileURLWithPath: trash).standardizedFileURL
        let target = URL(fileURLWithPath: item.originalPath).standardizedFileURL
        // File URLs for symlinks are intentionally checked at the parent level.
        guard isTrashParent(source), MaintenanceIdentity(source) == item.identity,
              !UninstallDiscovery.exists(target), target.path != "/", !target.path.hasPrefix("/System/"),
              target.path != FileServices.home.path,
              source.deletingLastPathComponent().standardizedFileURL.path == source.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path,
              target.deletingLastPathComponent().standardizedFileURL.path == target.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path else {
            throw AnalysisError("原位置已有文件、废纸篓文件已变化，或路径不可安全恢复；未覆盖任何文件。")
        }
        if target.path.hasPrefix("/Volumes/") {
            let parts = target.pathComponents
            guard parts.count > 2, FileServices.isPlainDirectory(URL(fileURLWithPath: "/Volumes/" + parts[2])) else { throw AnalysisError("请先连接原外接硬盘，再恢复。") }
        }
        return (source, target)
    }
    private static func isTrashParent(_ url: URL) -> Bool {
        // A trashed symbolic link must be checked without following its target.
        isTrash(url.deletingLastPathComponent().appendingPathComponent(".cherry-blossom-check"))
    }
    static func restore(_ original: RemovalReceipt, directory: URL = root, selectedPaths: Set<String>? = nil,
                        validate: (TrashedEntry) throws -> (URL, URL) = validateRestore) throws -> RemovalReceipt {
        guard var receipt = try ReceiptDatabase.shared.load(directory: directory, id: original.id).first else { throw AnalysisError("操作记录已不存在，请刷新后重试。") }
        if receipt.state == .restoring, let pending = receipt.pendingPath {
            for offset in stride(from: 0, to: receipt.movedCount, by: 200) {
                let page = try ReceiptDatabase.shared.entries(receipt.id, directory: directory, offset: offset)
                if let (index, item) = page.first(where: { $0.1.originalPath == pending }) {
                    let target = URL(fileURLWithPath: pending)
                    if let trash = item.trashPath, !UninstallDiscovery.exists(URL(fileURLWithPath: trash)), MaintenanceIdentity(target) == item.identity {
                        receipt.pendingPath = nil
                        try ReceiptDatabase.shared.recoveryState(receipt, directory: directory, restoredIndex: index)
                    } else if item.trashPath.map({ UninstallDiscovery.exists(URL(fileURLWithPath: $0)) }) == true {
                        // The previous move did not consume its source; retry through normal validation.
                        receipt.pendingPath = nil
                        try ReceiptDatabase.shared.recoveryState(receipt, directory: directory)
                    }
                    break
                }
            }
            guard receipt.pendingPath == nil else { throw AnalysisError("中断恢复的文件状态无法确认，请核对原位置与废纸篓；没有继续移动。") }
        }
        receipt.state = .restoring
        try ReceiptDatabase.shared.recoveryState(receipt, directory: directory)
        var failures: [String] = [], failureCount = 0, restored = 0
        // Two bounded passes preserve data-before-agent/link ordering for arbitrarily large receipts.
        for deferred in [false, true] {
            var offset = 0
            while true {
                let page = try ReceiptDatabase.shared.entries(receipt.id, directory: directory, offset: offset)
                if page.isEmpty { break }
                for (index, item) in page where !item.restored && (selectedPaths?.contains(item.originalPath) ?? true) && ((item.kind == .link || item.kind == .agent) == deferred) {
                    var moved = false
                    do {
                        try Task.checkCancellation()
                        let (source, target) = try validate(item)
                        guard FileServices.isPlainDirectory(target.deletingLastPathComponent()) else { throw AnalysisError("原父目录不存在，请先核对原位置。") }
                        receipt.pendingPath = target.path
                        try ReceiptDatabase.shared.recoveryState(receipt, directory: directory)
                        try FileManager.default.moveItem(at: source, to: target)
                        moved = true
                        var committed = receipt; committed.pendingPath = nil
                        try ReceiptDatabase.shared.recoveryState(committed, directory: directory, restoredIndex: index)
                        receipt = committed; restored += 1
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        failureCount += 1
                        if failures.count < 50 { failures.append(item.originalPath + "：" + error.localizedDescription) }
                        // A post-move persistence failure leaves pendingPath for reconciliation.
                        if moved { break }
                        receipt.pendingPath = nil
                        try ReceiptDatabase.shared.recoveryState(receipt, directory: directory)
                    }
                }
                if receipt.pendingPath != nil { break }
                offset += page.count
                if page.count < 200 { break }
            }
            if receipt.pendingPath != nil { break }
        }
        let suffix = failureCount > failures.count ? "\n另有 \(failureCount - failures.count) 项失败，请分批核对。" : ""
        receipt.notes.append(failureCount == 0 ? "本次恢复 \(restored) 项。启动代理保持停止，请按需启动原软件。" : "本次恢复 \(restored) 项；部分项目未恢复：\n" + failures.joined(separator: "\n") + suffix)
        if receipt.notes.count > 50 { receipt.notes.removeFirst(receipt.notes.count - 50) }
        let totals = try ReceiptDatabase.shared.load(directory: directory, id: receipt.id).first
        receipt.state = receipt.pendingPath != nil ? .restoring :
            (failureCount == 0 && totals?.restoredCount == totals?.movedCount ? .restored : .partialRestore)
        try ReceiptDatabase.shared.recoveryState(receipt, directory: directory)
        return try detail(receipt.id, directory: directory) ?? receipt
    }
}
