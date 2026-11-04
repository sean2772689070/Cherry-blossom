import Foundation
import AppKit
import Darwin
import MiniCareCore

enum MaintenanceExecutor {
    static func runningAny(_ ids: Set<String>) -> Bool { !ids.isDisjoint(with: Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))) }
    static func running(_ bundleID: String) -> Bool {
        NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == bundleID }
    }
    static func validate(_ entry: MaintenanceEntry) throws {
        guard entry.blocked == nil, MaintenanceIdentity(entry.url) == entry.identity else { throw AnalysisError("条目已变化或需要单独处理，请重新扫描。") }
        let parent = entry.url.deletingLastPathComponent().standardizedFileURL
        guard parent.path == parent.resolvingSymlinksInPath().standardizedFileURL.path else { throw AnalysisError("父目录已变为链接，请重新扫描。") }
        if entry.identity.isLink {
            guard let target = entry.originalLinkTarget,
                  entry.url.resolvingSymlinksInPath().standardizedFileURL.path == target else { throw AnalysisError("迁移链接目标已变化。") }
        } else {
            guard entry.url.standardizedFileURL.path == entry.url.resolvingSymlinksInPath().standardizedFileURL.path else { throw AnalysisError("路径已经发生变化。") }
        }
    }
    static func execute(_ plan: MaintenancePlan, selection: Set<String>, historyDirectory: URL = MaintenanceHistory.root,
                        inventoryLoader: () -> ApplicationInventory = FileServices.discoverApplications) throws -> RemovalReceipt {
        guard !plan.cancelled else { throw AnalysisError("扫描未完成，请重新扫描后操作。") }
        let chosen = plan.entries.filter { selection.contains($0.id) }
        guard !chosen.isEmpty, chosen.allSatisfy({ $0.blocked == nil }), selection.isSubset(of: Set(plan.entries.map(\.id))) else { throw AnalysisError("没有可执行的选择。") }
        var receipt = RemovalReceipt(id: UUID(), date: Date(), title: plan.title, appID: plan.app?.bundleID, files: [], failures: [], remaining: [], notes: [])
        receipt.state = .running
        receipt.plannedPaths = chosen.map { $0.url.path }
        receipt.estimatedBytes = chosen.reduce(0) { $0 + $1.bytes }
        if let app = plan.app {
            guard !running(app.bundleID), MaintenanceIdentity(URL(fileURLWithPath: app.path)) == app.identity,
                  Bundle(url: URL(fileURLWithPath: app.path))?.bundleIdentifier == app.bundleID else { throw AnalysisError("应用正在运行或已变化，请退出并重新扫描。") }
            let inventory = inventoryLoader()
            try inventory.requireComplete()
            let refreshed = UninstallDiscovery.prepare(app.installed, inventory: inventory.apps, measure: false)
            for entry in chosen {
                guard let current = refreshed.entries.first(where: { $0.id == entry.id }), current.blocked == nil else {
                    throw AnalysisError("\(entry.name) 的归属或共享状态已变化，请重新预览。")
                }
            }
        }
        if plan.app == nil {
            var installed = Set<String>()
            if chosen.contains(where: { $0.kind == .orphan }) {
                let inventory = inventoryLoader()
                try inventory.requireComplete()
                installed = try MaintenanceScans.protectedIdentifiers(inventory.apps)
            }
            let mounted: Set<String>? = chosen.contains(where: { $0.kind == .installer }) ? MaintenanceScans.mountedImages() : []
            for entry in chosen {
                switch entry.kind {
                case .orphan:
                    guard MaintenanceScans.managedOrphanLocation(entry.url), let id = entry.ownerID,
                          !MaintenanceScans.isProtected(id, installed: installed), !MaintenanceScans.hasRegisteredApplication(id), !running(id) else { throw AnalysisError("疑似残留已有关联应用，或不在本次允许范围内，请重新扫描。") }
                case .installer:
                    guard MaintenanceScans.installerExtensions.contains(entry.url.pathExtension.lowercased()),
                          plan.sourceRoots.contains(where: { entry.url.path.hasPrefix($0.path + "/") }), mounted?.contains(entry.url.path) != true,
                          entry.url.pathExtension.lowercased() != "dmg" || mounted != nil else { throw AnalysisError("安装包位置或挂载状态已变化，请重新扫描。") }
                default: throw AnalysisError("该操作缺少应用归属，请重新准备。")
                }
            }
        }
        // Validate the full set before moving its first file; then validate each
        // again so a scan result cannot authorize a replaced path.
        for entry in chosen { try validate(entry) }
        let loadedText = SystemCommand.data("/bin/launchctl", ["list"]).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let loaded = Set(loadedText.split(separator: "\n").compactMap { $0.split(separator: "\t").last.map(String.init) })
        let ordered = chosen.sorted {
            func priority(_ value: MaintenanceEntry) -> Int {
                if value.kind == .agent { return 0 }
                if value.kind == .application { return 3 }
                if value.kind == .link { return 2 }
                return 1
            }
            return priority($0) < priority($1)
        }
        // Discovery and validation are read-only. Journal before the first mutation.
        try MaintenanceHistory.save(receipt, directory: historyDirectory)
        for entry in ordered {
            if Task.isCancelled { receipt.notes.append("已停止后续处理，已完成项可从记录恢复。"); break }
            do {
                if let app = plan.app, running(app.bundleID) { throw AnalysisError("软件在操作时重新启动，已停止后续操作。") }
                // Keep the app available if an earlier component failed, so its
                // own uninstaller remains usable and the operation isn't called complete.
                if entry.kind == .application && !receipt.failures.isEmpty { throw AnalysisError("前面的关联项未全部处理，保留应用供继续处理。") }
                try validate(entry)
                var stoppedAgent = false
                if let label = entry.agentLabel, loaded.contains(label) {
                    guard SystemCommand.data("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"]) != nil else { throw AnalysisError("无法停止正在运行的启动代理，未移除此项。") }
                    stoppedAgent = true
                }
                var destination: NSURL?
                receipt.pendingPath = entry.url.path
                try MaintenanceHistory.save(receipt, directory: historyDirectory)
                do { try FileManager.default.trashItem(at: entry.url, resultingItemURL: &destination) }
                catch {
                    if stoppedAgent { _ = SystemCommand.data("/bin/launchctl", ["bootstrap", "gui/\(getuid())", entry.url.path]) }
                    throw error
                }
                let file = TrashedEntry(originalPath: entry.url.path, trashPath: destination?.path, identity: destination.flatMap { MaintenanceIdentity($0 as URL) } ?? entry.identity, kind: entry.kind, agentLabel: entry.agentLabel)
                receipt.files.append(file)
                receipt.pendingPath = nil
                try MaintenanceHistory.save(receipt, directory: historyDirectory)
                if destination == nil { receipt.notes.append("\(entry.url.path)：系统未返回废纸篓位置，请从访达恢复。") }
            } catch { receipt.failures.append(entry.url.path + "：" + error.localizedDescription) }
        }
        receipt.remaining = plan.entries.filter { UninstallDiscovery.exists($0.url) }.map { $0.url.path + ($0.blocked.map { " · " + $0 } ?? "") }
        receipt.notes += plan.issues.map { $0.path + " · " + $0.message }
        let hasUnknowns = !plan.issues.isEmpty || plan.entries.contains { $0.blocked != nil }
        receipt.notes.append(receipt.failures.isEmpty && receipt.remaining.isEmpty && !hasUnknowns
            ? "本次识别范围内的条目均已移到废纸篓，路径复查通过。"
            : "存在保留、未完成或需进一步检查的项目；请查看明细后再决定后续操作。")
        receipt.state = receipt.failures.isEmpty && receipt.remaining.isEmpty && !hasUnknowns ? .completed : .partial
        try MaintenanceHistory.save(receipt, directory: historyDirectory)
        return receipt
    }
}
