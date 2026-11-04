import Foundation
import AppKit
import MiniCareCore

@MainActor
final class AnalysisViewModel: ObservableObject {
    @Published var mode: AnalysisMode = .large
    @Published var root: URL?
    @Published var result: AnalysisResult?
    @Published var running = false
    @Published var progressText = ""
    @Published var error: String?
    @Published var minimumMB: Int = 100
    @Published var oldDays: Int = 180
    @Published var selected = Set<String>()
    @Published var confirm = false
    @Published var removing = false
    var protectedRunningIDs: Set<String> = []
    @Published var receipt: RemovalReceipt?
    private var task: Task<Void, Never>?
    private var progressTask: Task<Void, Never>?

    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.prompt = "扫描这个目录"
        if panel.runModal() == .OK, let url = panel.url { start(url) }
    }

    func start(_ url: URL, photoAfter: String? = nil, photoOverlap: [AnalysisFile] = []) {
        guard !running else { return }
        root = url.resolvingSymlinksInPath().standardizedFileURL; result = nil; selected = []; running = true; error = nil
        let progress = ScanProgress(), mode = mode, minimumMB = minimumMB, oldDays = oldDays
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.progressText = progress.get()
                do { try await Task.sleep(for: .seconds(0.5)) } catch { return }
            }
        }
        task = Task {
            let worker = Task.detached(priority: .utility) { () throws -> AnalysisResult in
                switch mode {
                case .large, .old: return try FileAnalysis.largeOrOld(url, mode: mode, minimumBytes: Int64(minimumMB) * 1_000_000, olderThanDays: oldDays, progress: progress)
                case .duplicates: return try FileAnalysis.duplicates(url, progress: progress)
                case .photos: return try PhotoAnalysis.scan(url, progress: progress, after: photoAfter, overlap: photoOverlap)
                }
            }
            do { result = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() }) }
            catch is CancellationError { error = "扫描已停止。" }
            catch { self.error = error.localizedDescription }
            progressTask?.cancel(); progressTask = nil; running = false
        }
    }

    func continuePhotos() {
        guard mode == .photos, let root, let result, !running, !removing, !result.cancelled, let after = result.nextPhotoPage else { return }
        start(root, photoAfter: after, photoOverlap: result.photoOverlap)
    }
    func cancel() { task?.cancel() }
    func reset() { if !running { result = nil; selected = [] } }
    var selection: [AnalysisFile] {
        guard let result else { return [] }
        return (result.files + result.groups.flatMap(\.files)).filter { selected.contains($0.id) }
    }
    var selectionBytes: Int64 { selection.reduce(0) { $0 + $1.identity.bytes } }

    func toggle(_ file: AnalysisFile, group: FileGroup? = nil) {
        guard !removing else { return }
        if selected.contains(file.id) { selected.remove(file.id); return }
        if let group, group.files.filter({ !selected.contains($0.id) }).count <= 1 {
            error = "每组至少保留一个文件。"; return
        }
        selected.insert(file.id)
    }

    func removeSelected() async {
        guard let result, !removing else { return }
        let selection = selection, selected = selected, mode = mode
        let estimate = selectionBytes, runningIDs = protectedRunningIDs
        removing = true
        let outcome = await Task.detached(priority: .utility) { () -> RemovalReceipt in
            var receipt = RemovalReceipt(id: UUID(), date: Date(), title: "文件整理 · " + mode.rawValue, appID: nil, files: [], failures: [], remaining: [], notes: [])
            receipt.state = .running; receipt.estimatedBytes = estimate; receipt.plannedPaths = selection.map { $0.url.path }
            do {
                try MaintenanceHistory.save(receipt)
                var keeperCache: [String: FileIdentity] = [:]
                for file in selection {
                    if Task.isCancelled { receipt.remaining += selection.filter { candidate in !receipt.files.contains { $0.originalPath == candidate.id } }.map(\.id); break }
                    do {
                        guard !MaintenanceExecutor.runningAny(runningIDs) else { throw AnalysisError("对应软件已重新启动，保留附件。") }
                        let url = file.url.standardizedFileURL
                        try FileAnalysis.validateRemoval(file, result: result, selected: selected, mode: mode, keeperCache: &keeperCache)
                        guard FileIdentity(url) == file.identity else { throw AnalysisError("文件已变化。") }
                        try MaintenanceHistory.moveToTrash(url, kind: .file, receipt: &receipt)
                    } catch { receipt.failures.append(file.name + "：" + error.localizedDescription); receipt.remaining.append(file.url.path) }
                }
                receipt.state = receipt.failures.isEmpty && receipt.remaining.isEmpty ? .completed : .partial
                try MaintenanceHistory.save(receipt)
            } catch { receipt.failures.append("记录保存失败：" + error.localizedDescription) }
            return receipt
        }.value
        receipt = outcome
        removing = false; confirm = false
        let removed = Set(selection.filter { !FileManager.default.fileExists(atPath: $0.url.path) }.map(\.id))
        self.selected.subtract(removed)
        var updated = result
        updated.files.removeAll { removed.contains($0.id) }
        updated.groups = result.groups.compactMap { group in
            let remaining = group.files.filter { !removed.contains($0.id) }
            return remaining.count > 1 ? FileGroup(id: group.id, files: remaining, evidence: group.evidence) : nil
        }
        self.result = updated
        error = "已移动 \(outcome.files.count) 个文件到废纸篓。" + (outcome.failures.isEmpty ? "" : "\n" + outcome.failures.prefix(10).joined(separator: "\n"))
    }
}
