import Foundation
import Observation
import AppKit
import MiniCareCore

@MainActor @Observable
final class AppMaintenanceModel {
    var inventory: [InstalledApp] = []
    var inventoryIssues: [MaintenanceIssue] = []
    var duplicates: [DuplicateAppGroup] = []
    var loading = false
    var preparing = false
    var scanning = false
    var busy = false
    var message: String?
    var status = ""
    var scan: MaintenanceScan?
    var plan: MaintenancePlan?
    var historyIssues: [String] = []
    var historySearch = ""
    var history: [RemovalReceipt] = []
    var restoreCandidate: RemovalReceipt?
    var selectedRestorePaths: Set<String>?
    var pagingHistory = false
    var hasMoreHistory = true
    var lastReceipt: RemovalReceipt?
    var installerRoot: URL?
    var customFolders = UserDefaults.standard.stringArray(forKey: "applicationSearchFolders") ?? []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var progressTask: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()

    func load(force: Bool = false) async {
        guard !loading else { return }
        loading = true
        let discovery = await ApplicationInventoryCache.shared.load(force: force)
        let apps = discovery.apps
        guard !Task.isCancelled else { loading = false; return }
        inventoryIssues = discovery.issues
        inventory = apps
        duplicates = UninstallDiscovery.duplicateGroups(apps)
        let query = historySearch
        do { history = try await Task.detached(priority: .utility) { try MaintenanceHistory.summaries(search: query) }.value; hasMoreHistory = history.count == 30; historyIssues = MaintenanceHistory.issues() }
        catch { message = "操作记录无法加载：" + error.localizedDescription }
        loading = false
    }
    func loadHistoryPage() async {
        guard !pagingHistory, hasMoreHistory else { return }
        pagingHistory = true; defer { pagingHistory = false }
        let offset = history.count, query = historySearch
        do { let next = try await Task.detached(priority: .utility) { try MaintenanceHistory.summaries(offset: offset, search: query) }.value; guard query == historySearch else { return }; history.append(contentsOf: next); hasMoreHistory = next.count == 30 }
        catch { message = error.localizedDescription }
    }
    func searchHistory() async {
        let query = historySearch
        do {
            let values = try await Task.detached(priority: .utility) { try MaintenanceHistory.summaries(search: query) }.value
            guard query == historySearch, !Task.isCancelled else { return }
            history = values; hasMoreHistory = values.count == 30; historyIssues = MaintenanceHistory.issues()
        } catch { message = error.localizedDescription }
    }
    func releaseDetails(except id: UUID?) {
        for index in history.indices where history[index].id != id && !history[index].files.isEmpty {
            let moved = history[index].movedCount, restored = history[index].restoredCount, recoverable = history[index].recoverableCount
            history[index].files = []; history[index].totalFiles = moved; history[index].totalRestored = restored; history[index].totalRecoverable = recoverable
        }
    }
    func prepareRestore(_ receipt: RemovalReceipt, path: String? = nil) {
        selectedRestorePaths = path.map { [$0] }; restoreCandidate = receipt
    }
    func loadDetail(_ id: UUID, limit: Int = 200) async {
        do {
            let receipt = try await Task.detached(priority: .utility) { try MaintenanceHistory.detail(id, limit: limit) }.value
            if let receipt, let index = history.firstIndex(where: { $0.id == id }) { history[index] = receipt }
        } catch { message = error.localizedDescription }
    }
    func addFolder() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true; picker.canChooseFiles = false; picker.allowsMultipleSelection = false
        picker.prompt = "添加应用搜索位置"
        guard picker.runModal() == .OK, let url = picker.url else { return }
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        if !customFolders.contains(path) { customFolders.append(path) }
        UserDefaults.standard.set(customFolders, forKey: "applicationSearchFolders")
        Task { await load(force: true) }
    }
    func removeFolder(_ path: String) {
        customFolders.removeAll { $0 == path }
        UserDefaults.standard.set(customFolders, forKey: "applicationSearchFolders")
        Task { await load(force: true) }
    }
    func preview(_ app: InstalledApp) {
        guard !preparing, !scanning, !busy else { return }
        guard !MaintenanceExecutor.running(app.bundleID) else { message = "请先退出 \(app.name)，再准备卸载。"; return }
        preparing = true
        let apps = inventory, issues = inventoryIssues
        let token = UUID(); generation = token
        worker = Task {
            let child = Task.detached(priority: .utility) { UninstallDiscovery.prepare(app, inventory: apps, inventoryIssues: issues) }
            let value = await withTaskCancellationHandler(operation: { await child.value }, onCancel: { child.cancel() })
            guard generation == token else { return }
            preparing = false
            guard !Task.isCancelled, !value.cancelled else { status = "已取消卸载预览。"; return }
            plan = value
        }
    }
    func scanOrphans() {
        guard !scanning, !preparing, !busy else { return }
        let apps = inventory, issues = inventoryIssues
        startScan { progress in
            var result = MaintenanceScans.orphans(inventory: apps, progress: progress)
            result.issues += issues
            if !issues.isEmpty {
                for index in result.entries.indices {
                    result.entries[index].blocked = "应用清单存在无法访问的位置，无法可靠判断孤立状态；请先解决上方位置问题。"
                }
            }
            return result
        }
    }
    func chooseInstallers() {
        guard !scanning, !busy else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true; picker.canChooseFiles = false; picker.allowsMultipleSelection = false
        picker.directoryURL = FileServices.home.appendingPathComponent("Downloads"); picker.prompt = "扫描安装包"
        guard picker.runModal() == .OK, let root = picker.url else { return }
        installerRoot = root.standardizedFileURL
        startScan { progress in MaintenanceScans.installers(root: root, progress: progress) }
    }
    private func startScan(_ operation: @escaping @Sendable (ScanProgress) -> MaintenanceScan) {
        scanning = true; scan = nil; status = "准备扫描…"
        let progress = ScanProgress(), token = UUID(); generation = token
        progressTask?.cancel()
        progressTask = Task {
            while !Task.isCancelled {
                status = progress.get()
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            }
        }
        worker = Task {
            let child = Task.detached(priority: .utility) { operation(progress) }
            let result = await withTaskCancellationHandler(operation: { await child.value }, onCancel: { child.cancel() })
            guard generation == token else { return }
            progressTask?.cancel(); scanning = false; scan = result
            status = result.cancelled ? "已取消；请重新扫描后操作。" : "已检查 \(result.visited) 项 · \(result.entries.count) 项结果" + (result.limited ? " · 达到显示上限，请缩小扫描范围" : "")
        }
    }
    func cancel() {
        worker?.cancel(); progressTask?.cancel()
    }
    func discardScan() {
        cancel(); generation = UUID(); preparing = false; scanning = false
        scan = nil; status = ""
    }
    func previewScan(_ title: String, selected: Set<String>) {
        guard let scan, !scan.cancelled, !scanning, !busy else { return }
        var value = MaintenancePlan(title: title, app: nil, entries: scan.entries.filter { selected.contains($0.id) }, issues: scan.issues)
        for index in value.entries.indices { value.entries[index].defaultSelected = value.entries[index].blocked == nil }
        value.sourceRoots = installerRoot.map { [$0] } ?? []
        plan = value
    }
    func execute(_ value: MaintenancePlan, selected: Set<String>) async {
        guard !busy else { return }
        busy = true
        do {
            let receipt = try await Task.detached(priority: .utility) { try MaintenanceExecutor.execute(value, selection: selected) }.value
            lastReceipt = receipt
            message = "已移动 \(receipt.files.count) 项到废纸篓。\n" + (receipt.notes.last ?? "")
                + (receipt.failures.isEmpty ? "" : "\n失败 \(receipt.failures.count) 项，可在记录中查看。")
            plan = nil
            // Results are intentionally invalidated after a mutation; an old
            // discovery list must never authorize a second operation.
            scan = nil; status = "处理记录已保存；再次处理前请重新扫描。"
            await load(force: true)
        } catch { message = error.localizedDescription }
        busy = false
    }
    func restore(_ receipt: RemovalReceipt) async {
        guard !busy else { return }
        busy = true
        do {
            let selection = selectedRestorePaths
            let updated = try await Task.detached(priority: .utility) { try MaintenanceHistory.restore(receipt, selectedPaths: selection) }.value
            lastReceipt = updated
            message = updated.notes.last
            await load(force: true)
        } catch { message = error.localizedDescription }
        restoreCandidate = nil; busy = false
    }
}
