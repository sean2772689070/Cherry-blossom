import SwiftUI
import AppKit
import Observation
import MiniCareCore
import MiniCareUI
import QuickLook

@MainActor @Observable final class JunkCleanupModel {
    var scan: JunkScanResult?
    var selected = Set<String>()
    var category = "全部类别"
    var minimumDays = 30
    var query = ""
    var page = 0
    var scanning = false
    var busy = false
    var status = "尚未扫描"
    var error: String?
    var protection = JunkProtectionSettings()
    var protectionReady = false
    var pending: [JunkPendingRecord] = []
    var receipt: RemovalReceipt?
    var confirm = false
    var recoveryCandidate: JunkPendingRecord?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var progressTask: Task<Void, Never>?
    @ObservationIgnored private var cleanupTask: Task<Void, Never>?
    var filtered: [JunkCandidate] { (scan?.candidates ?? []).filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.url.path.localizedCaseInsensitiveContains(query) } }
    var selectedFiles: [JunkCandidate] { (scan?.candidates ?? []).filter { selected.contains($0.id) } }
    var selectedBytes: Int64 { selectedFiles.reduce(0) { $0 + $1.allocatedBytes } }
    var pageCount: Int { max(1, (filtered.count + 99) / 100) }
    var visible: [JunkCandidate] { Array(filtered.dropFirst(min(page, pageCount - 1) * 100).prefix(100)) }
    func load() async {
        do {
            let value = try await Task.detached(priority: .utility) { (try JunkProtectionSettings.load(), try JunkPendingStore.reconcileCompleted()) }.value
            protection = value.0; protectionReady = true; pending = value.1
        } catch { self.error = error.localizedDescription; protectionReady = false }
    }
    func invalidate() { guard !scanning, !busy else { return }; scan = nil; selected = []; page = 0; status = "条件已变化，请重新扫描" }
    func start() {
        guard !scanning, !busy, protectionReady else { return }
        scanning = true; scan = nil; selected = []; error = nil; page = 0; status = "准备按安全规则扫描…"
        let categories = category == "全部类别" ? Set(JunkCategory.allCases) : Set(JunkCategory.allCases.filter { $0.rawValue == category })
        let days = minimumDays, progress = JunkScanProgress()
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.status = progress.get()
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
        }
        scanTask = Task {
            defer { scanning = false; progressTask?.cancel(); progressTask = nil }
            let worker = Task.detached(priority: .utility) { () throws -> JunkScanResult in
                let settings = try JunkProtectionSettings.load()
                return SafeJunkScanner.scan(protection: settings, activity: JunkActivityReader.capture(), categories: categories, minimumDays: days, progress: progress)
            }
            do {
                let value = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                scan = value; status = value.cancelled ? "扫描已停止，请重新扫描后处理" : "已检查\(value.visited.formatted())项 · \(value.candidates.count)个候选文件 · 默认不勾选"
            } catch { self.error = error.localizedDescription }
        }
    }
    func stop() { scanTask?.cancel(); cleanupTask?.cancel() }
    func clean() {
        guard let scan, !busy, !selected.isEmpty else { return }
        let selection = selected; busy = true
        cleanupTask = Task {
            defer { busy = false; confirm = false }
            let worker = Task.detached(priority: .utility) { try JunkCleanupExecutor.execute(scan, selected: selection) }
            do {
                receipt = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                self.scan = nil; selected = []; status = "处理结果已记录，后续处理请重新扫描"
            } catch { self.error = error.localizedDescription; self.scan = nil; selected = [] }
            await load()
        }
    }
    func protect(_ url: URL) {
        guard !busy, !scanning else { return }
        do {
            var latest = try JunkProtectionSettings.load()
            if !latest.paths.contains(url.standardizedFileURL.path) { latest.paths.append(url.standardizedFileURL.path) }
            try latest.save(); protection = latest; protectionReady = true; invalidate()
        } catch { self.error = error.localizedDescription; protectionReady = false }
    }
    func removeProtection(_ path: String) {
        do { var latest = try JunkProtectionSettings.load(); latest.paths.removeAll { $0 == path }; try latest.save(); protection = latest; invalidate() }
        catch { self.error = error.localizedDescription }
    }
    func restore(_ record: JunkPendingRecord) async {
        busy = true; defer { busy = false; recoveryCandidate = nil }
        do { try await Task.detached(priority: .utility) { try JunkPendingStore.restore(record) }.value; await load(); invalidate() }
        catch { self.error = error.localizedDescription }
    }
}

struct SafeJunkPage: View {
    @State private var model = JunkCleanupModel()
    @State private var preview: URL?
    @State private var removeProtection: String?
    var body: some View {
        PageHeading(title: "垃圾清理", subtitle: "只识别明确可再生的缓存与过期诊断；先核对，再决定。")
        Card {
            HStack {
                VStack(alignment: .leading, spacing: 8) {
                    Label("重要数据始终保留", systemImage: "checkmark.shield")
                        .font(.headline).foregroundStyle(CareTheme.accent)
                    Text("不扫描文档、下载、照片、聊天附件、邮件、密码、数据库、项目、备份和系统目录。不会清空废纸篓，也不会删除目录或未知文件。").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if model.scanning || model.busy { Button("停止") { model.stop() } }
                else { Button(model.scan == nil ? "扫描垃圾" : "重新扫描") { model.start() }.buttonStyle(.borderedProminent).disabled(!model.protectionReady) }
            }
            HStack {
                Picker("扫描类别", selection: $model.category) {
                    Text("全部类别").tag("全部类别")
                    ForEach(JunkCategory.allCases) { Text($0.rawValue).tag($0.rawValue) }
                }.frame(maxWidth: 260)
                Picker("保留期限", selection: $model.minimumDays) {
                    Text("至少7天未使用").tag(7); Text("至少30天未使用").tag(30); Text("至少90天未使用").tag(90)
                }.frame(maxWidth: 300)
            }.disabled(model.scanning || model.busy)
            Text("每条规则还设置自己的最低期限：网页缓存7天、编译缓存14天、npm与诊断报告30天。最近使用、用户标签或归属不明的文件保留；软件运行中不允许处理其缓存。").font(.caption).foregroundStyle(.secondary)
            HStack { if model.scanning || model.busy { ProgressView().controlSize(.small) }; Text(model.busy ? "正在逐项核验并移到废纸篓，已开始项目会安全收尾…" : model.status).font(.caption).foregroundStyle(.secondary) }
        }
        if let error = model.error {
            Card(title: "需要处理") { Text(error).font(.callout).foregroundStyle(.orange).textSelection(.enabled); Button("重新读取保护名单与恢复记录") { Task { await model.load() } }.disabled(model.busy || model.scanning) }
        }
        if !model.pending.isEmpty { recovery }
        if let receipt = model.receipt { MaintenanceOutcomeView(receipt: receipt) }
        if let scan = model.scan {
            Card {
                HStack { Text("候选文件 \(scan.candidates.count) 项 · 估算分配空间 \(Format.bytes(scan.bytes))").font(.headline); Spacer(); Text("规则 " + scan.policyVersion).font(.caption).foregroundStyle(.secondary) }
                Text("\(scan.protected.formatted())项因范围、结构、期限、标记等规则保留；\(scan.skipped)项未能完整读取。该计数只覆盖已检查范围，不代表整台Mac没有其他数据。").font(.caption).foregroundStyle(.secondary)
                if scan.limited { Text("达到本次30秒、200,000项或3,000个结果预算；显示的是已核验候选，可选择更长保留期限或单一类别继续扫描。").font(.caption).foregroundStyle(.secondary) }
                if scan.cancelled { Text("扫描已停止，当前结果不能执行清理。").font(.callout).foregroundStyle(.orange) }
                if !scan.issues.isEmpty {
                    DisclosureGroup("无法读取或已保留的位置说明") { ForEach(Array(scan.issues.enumerated()), id: \.offset) { _, issue in Text(issue).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) } }
                }
                HStack {
                    TextField("搜索名称或路径", text: $model.query).textFieldStyle(.roundedBorder)
                    Button("取消选择") { model.selected = [] }.disabled(model.busy)
                    Text("已选\(model.selected.count)项 · \(Format.bytes(model.selectedBytes))").font(.caption).monospacedDigit()
                    Button("预览清理…") { model.confirm = true }.buttonStyle(.borderedProminent).disabled(model.selected.isEmpty || model.selected.count > 500 || scan.cancelled || model.busy || model.scanning)
                }
                if model.selected.count > 500 { Text("每次最多处理500个文件，请分批选择。").font(.caption).foregroundStyle(.orange) }
                if scan.candidates.isEmpty { Text("本次规则内没有可显示的候选。未识别、近期使用或迁移链接中的文件均保留，没有为了增加清理量扩大范围。").foregroundStyle(.secondary) }
            }
            Card(title: "逐项核对文件") {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.visible) { candidate in
                        JunkCandidateRow(candidate: candidate, selected: model.selected.contains(candidate.id), disabled: model.busy || scan.cancelled, toggle: {
                            if model.selected.contains(candidate.id) { model.selected.remove(candidate.id) } else { model.selected.insert(candidate.id) }
                        }, protect: { model.protect(candidate.url) }, preview: { preview = candidate.url })
                        Divider()
                    }
                }
                HStack { Button("上一页") { model.page = max(0, model.page - 1) }.disabled(model.page == 0); Spacer(); Text("第\(min(model.page + 1, model.pageCount)) / \(model.pageCount)页 · 每页最多100项").font(.caption); Spacer(); Button("下一页") { model.page += 1 }.disabled(model.page + 1 >= model.pageCount) }
            }
        }
        protection
        Card(title: "清理依据与恢复") {
            Text("采用明确目录与文件结构白名单，不根据“体积大”“时间久”或“系统数据”标签认定垃圾。规则不覆盖通用临时目录、安装包、语言文件、Time Machine快照和AI模型。清理缓存可能增加下次下载或构建时间，不承诺加速。").font(.caption).foregroundStyle(.secondary)
            Text("所有文件默认不选。确认后只移动所选文件；处理前后核对身份，发生冲突则停止并保留原件。文件移到废纸篓后可在操作记录恢复；清空废纸篓后无法通过记录恢复。").font(.caption).foregroundStyle(.secondary)
            HStack { Link("Apple 缓存与临时文件说明", destination: URL(string: "https://developer.apple.com/documentation/foundation/using-the-file-system-effectively")!); Spacer(); Button("操作记录与恢复") { DistributedNotificationCenter.default().postNotificationName(Notification.Name("local.sean.MiniCare.showPage"), object: "apps-history", userInfo: nil, deliverImmediately: true) } }
        }
        Color.clear.frame(height: 0)
            .task { await model.load() }
            .onDisappear { model.stop() }
            .onChange(of: model.category) { _, _ in model.invalidate() }
            .onChange(of: model.minimumDays) { _, _ in model.invalidate() }
            .onChange(of: model.query) { _, _ in model.page = 0 }
            .quickLookPreview($preview)
            .sheet(isPresented: $model.confirm) { confirmation }
            .confirmationDialog("移除这个位置的保护？", isPresented: Binding(get: { removeProtection != nil }, set: { if !$0 { removeProtection = nil } }), titleVisibility: .visible) {
                if let path = removeProtection { Button("移除保护", role: .destructive) { model.removeProtection(path); removeProtection = nil } }
                Button("取消", role: .cancel) { removeProtection = nil }
            } message: { Text("只影响后续扫描；内置的重要目录和文件保护仍然生效。") }
            .confirmationDialog("恢复暂存文件到原位置？", isPresented: Binding(get: { model.recoveryCandidate != nil }, set: { if !$0 { model.recoveryCandidate = nil } }), titleVisibility: .visible) {
                if let record = model.recoveryCandidate { Button("核验并恢复") { Task { await model.restore(record) } } }
                Button("取消", role: .cancel) { model.recoveryCandidate = nil }
            } message: { Text("只恢复身份一致的暂存文件；原位置有同名文件时保留两者，不覆盖。") }
    }
    private var protection: some View {
        Card(title: "保护名单") {
            Text("添加文件或文件夹后，后续扫描和执行都跳过它及其子项。保护名单异常时停止清理，不会退回空名单继续处理。").font(.caption).foregroundStyle(.secondary)
            ForEach(model.protection.paths, id: \.self) { path in HStack { Text(path).font(.caption).textSelection(.enabled); Spacer(); Button("移除保护…") { removeProtection = path }.disabled(model.busy || model.scanning) } }
            Button("添加保护位置…") {
                let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = true; panel.prompt = "保护这个位置"
                if panel.runModal() == .OK, let url = panel.url { model.protect(url) }
            }.disabled(model.busy || model.scanning)
        }
    }
    private var recovery: some View {
        Card(title: "上次清理的暂存文件需要核对") {
            Text("不会自动重跑或删除这些文件。若已移到废纸篓，请使用操作记录恢复；仍在暂存目录的文件可核验后恢复原位置。").font(.caption).foregroundStyle(.secondary)
            ForEach(model.pending) { record in HStack {
                VStack(alignment: .leading, spacing: 4) { Text(record.originalPath).font(.caption).textSelection(.enabled); Text(record.stageDirectory).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled) }
                Spacer(); Button("查看暂存位置") { NSWorkspace.shared.open(URL(fileURLWithPath: record.stageDirectory)) }; Button("恢复原位置…") { model.recoveryCandidate = record }.disabled(model.busy)
            } }
        }
    }
    private var confirmation: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("确认移到废纸篓").font(.title2.bold())
            Text("仅处理下列\(model.selected.count)个文件，估算\(Format.bytes(model.selectedBytes))。保留原目录，不会清空废纸篓。请先退出对应软件与构建任务；清理后可能需要重新下载或构建。").foregroundStyle(.secondary)
            ScrollView { LazyVStack(alignment: .leading, spacing: 12) { ForEach(model.selectedFiles) { file in VStack(alignment: .leading, spacing: 4) { Text(file.url.path).font(.caption).textSelection(.enabled); Text(file.impact).font(.caption2).foregroundStyle(.secondary) } } } }.frame(maxHeight: 320)
            HStack { if model.busy { ProgressView().controlSize(.small); Button("停止后续处理") { model.stop() } }; Spacer(); Button("取消") { model.confirm = false }.disabled(model.busy); Button("确认移到废纸篓", role: .destructive) { model.clean() }.buttonStyle(.borderedProminent).tint(CareTheme.accent).disabled(model.busy) }
        }.padding(26).frame(width: 700).interactiveDismissDisabled(model.busy)
    }
}
private struct JunkCandidateRow: View {
    let candidate: JunkCandidate
    let selected: Bool
    let disabled: Bool
    let toggle: () -> Void
    let protect: () -> Void
    let preview: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Toggle("选择 " + candidate.url.lastPathComponent, isOn: Binding(get: { selected }, set: { _ in toggle() })).labelsHidden().toggleStyle(.checkbox).disabled(disabled || candidate.blocked != nil)
            VStack(alignment: .leading, spacing: 5) {
                Text(candidate.title + " · " + candidate.url.lastPathComponent).font(.callout.weight(.medium)).lineLimit(1)
                Text(candidate.url.path).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                Text(candidate.reason).font(.caption2).foregroundStyle(.secondary)
                Text(candidate.blocked ?? candidate.impact).font(.caption).foregroundStyle(candidate.blocked == nil ? Color.secondary : .orange)
            }
            Spacer(); Text(Format.bytes(candidate.allocatedBytes)).font(.callout).monospacedDigit()
            Menu { Button("快速预览", action: preview); Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([candidate.url]) }; Button("加入保护名单", action: protect) } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("预览、定位与保护").disabled(disabled)
        }.padding(.vertical, 12)
    }
}
