import MiniCareUI
import SwiftUI
import AppKit
import MiniCareCore

@MainActor
final class TargetedCleanupModel: ObservableObject {
    @Published var category: CleanupCategory = .application
    @Published var items: [CleanupTarget] = []
    @Published var issues: [MaintenanceIssue] = []
    private var worker: Task<Void, Never>?
    @Published var attachments: [AttachmentRoot] = []
    @Published var selected = Set<String>()
    @Published var loading = false
    @Published var scanned = false
    @Published var confirm = false
    @Published var busy = false
    @Published var message: String?
    @Published var receipt: RemovalReceipt?
    @Published var selectedAttachment: AttachmentRoot?
    var selectedItems: [CleanupTarget] { items.filter { selected.contains($0.id) } }
    var selectedBytes: Int64 { selectedItems.reduce(0) { $0 + $1.bytes } }

    func scan() {
        guard !loading && !busy else { return }
        selected = []; items = []; issues = []; loading = true; scanned = false
        let category = category
        worker = Task {
            let child = Task.detached(priority: .utility) {
                let apps = category == .application ? FileServices.applications() : []
                return (TargetedCleanup.scanReport(apps: apps, category: category), category == .chat ? TargetedCleanup.attachmentRoots() : [])
            }
            let values = await withTaskCancellationHandler(operation: { await child.value }, onCancel: { child.cancel() })
            guard !Task.isCancelled else { loading = false; return }
            items = values.0.items; issues = values.0.issues; attachments = values.1; loading = false; scanned = true
        }
    }
    func cancel() { worker?.cancel() }
    func remove() async {
        let chosen = selectedItems
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let blocked = chosen.filter { !$0.runningIDs.isDisjoint(with: running) }
        guard blocked.isEmpty else { message = "请先退出这些清理项对应的软件：\n" + blocked.map(\.name).joined(separator: "\n"); confirm = false; return }
        busy = true
        let allowed = items
        let estimate = selectedBytes
        let outcome = await Task.detached(priority: .utility) { () -> RemovalReceipt in
            var receipt = RemovalReceipt(id: UUID(), date: Date(), title: "专项清理", appID: nil, files: [], failures: [], remaining: [], notes: [])
            receipt.state = "running"; receipt.plannedPaths = chosen.flatMap { $0.urls.map(\.path) }; receipt.estimatedBytes = estimate
            do {
                try MaintenanceHistory.save(receipt)
                for item in chosen {
                    do {
                        guard !MaintenanceExecutor.runningAny(item.runningIDs) else { throw AnalysisError("对应软件已重新启动，停止处理。") }
                        try TargetedCleanup.trash(item, allowed: allowed) { url in
                            if MaintenanceExecutor.runningAny(item.runningIDs) { throw AnalysisError("对应软件已重新启动，保留数据库文件。") }
                            try MaintenanceHistory.moveToTrash(url, receipt: &receipt)
                        } }
                    catch { receipt.failures.append(item.name + "：" + error.localizedDescription); receipt.remaining.append(item.id) }
                }
                receipt.state = receipt.failures.isEmpty ? "completed" : "partial"
                try MaintenanceHistory.save(receipt)
            } catch { receipt.failures.append("记录保存失败：" + error.localizedDescription) }
            return receipt
        }.value
        receipt = outcome
        busy = false; confirm = false
        selected = Set(outcome.remaining)
        message = "已将 \(outcome.files.count) 项移到废纸篓，记录可在应用管理中恢复。" + (outcome.failures.isEmpty ? "" : "\n部分项目未完成：\n" + outcome.failures.prefix(10).joined(separator: "\n"))

    }
}

struct TargetedCleanupPage: View {
    @StateObject private var model = TargetedCleanupModel()
    @State private var account = "全部账号"
    @State private var attachmentLimit = 12
    var body: some View {
        PageHeading(title: "隐私与专项清理", subtitle: "按已安装应用生成缓存、浏览器隐私和聊天软件专项方案。")
        Card {
            Picker("类型", selection: $model.category) {
                ForEach(CleanupCategory.allCases) { category in Text(category.rawValue).tag(category) }
            }.pickerStyle(.segmented).disabled(model.loading || model.busy)
            Text(model.category == .privacy ? "历史记录和 Cookie 分开选择；Cookie 清理会导致部分网站退出登录。先退出相应浏览器，再执行清理。" : model.category == .chat ? "缓存与聊天附件分开处理。聊天数据库不在清理范围中；附件需要进入单独的文件预览。" : "仅处理明确的用户级缓存和日志位置。应用、文档、项目、容器数据库与系统资源不在这些清理项中。")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                if model.loading { ProgressView().controlSize(.small); Text("正在计算占用…").foregroundStyle(.secondary); Button("停止") { model.cancel() } }
                Spacer()
                Button("扫描\(model.category.rawValue)") { model.scan() }.buttonStyle(.borderedProminent).disabled(model.loading || model.busy)
            }
        }
        .onChange(of: model.category) { _, _ in model.items = []; model.attachments = []; model.selected = []; model.scanned = false }
        if !model.issues.isEmpty { Card(title: "部分位置不可访问，统计不完整") { ForEach(model.issues) { Text($0.path + "：" + $0.message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) } } }
        if model.category == .chat && model.scanned && model.attachments.isEmpty { Text("当前路径规则 \(TargetedCleanup.pathRulesVersion) 未发现可访问的附件目录。可能是版本路径不受支持、没有附件或缺少权限；不会猜测聊天数据库位置。").font(.caption).foregroundStyle(.secondary) }
        if let receipt = model.receipt { MaintenanceOutcomeView(receipt: receipt) }
        if model.scanned && model.items.isEmpty {
            Text("没有发现可访问且占用空间的匹配项目。受保护目录可能需要完全磁盘访问权限。").font(.callout).foregroundStyle(.secondary)
        }
        if !model.items.isEmpty {
            Card {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.items) { item in
                        HStack(alignment: .top, spacing: 12) {
                            Toggle("选择 \(item.name)", isOn: Binding(get: { model.selected.contains(item.id) }, set: { if $0 { model.selected.insert(item.id) } else { model.selected.remove(item.id) } })).labelsHidden().toggleStyle(.checkbox)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(item.name).font(.headline)
                                Text(item.detail).font(.caption).foregroundStyle(.secondary)
                                ForEach(item.urls, id: \.path) { url in
                                    Text(url.path).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                                if item.skipped > 0 { Text("\(item.skipped) 项未能读取，大小统计不完整。").font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer(); Text(Format.bytes(item.bytes)).monospacedDigit()
                            if let url = item.urls.first { revealButton(url) }
                        }.padding(.vertical, 12)
                        Divider()
                    }
                }
                HStack {
                    Text("已选 \(model.selected.count) 项 · 约 \(Format.bytes(model.selectedBytes))").font(.headline)
                    Spacer()
                    Button("预览清理") { model.confirm = true }.buttonStyle(.borderedProminent).disabled(model.selected.isEmpty || model.busy)
                }
            }
        }
        if model.category == .chat && !model.attachments.isEmpty {
            Card(title: "聊天附件分析") {
                Text("只按体积列出附件。图片和视频可能无法再次下载，删除后会影响聊天中的打开与预览。").font(.caption).foregroundStyle(.secondary)
                Picker("账号", selection: $account) {
                    Text("全部账号").tag("全部账号")
                    ForEach(Array(Set(model.attachments.map(\.account))).sorted(), id: \.self) { Text($0).tag($0) }
                }
                let roots = model.attachments.filter { account == "全部账号" || $0.account == account }
                ForEach(Array(roots.prefix(attachmentLimit))) { attachment in
                    HStack {
                        VStack(alignment: .leading, spacing: 5) { Text(attachment.name).font(.headline); Text(attachment.url.path).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                        Spacer(); revealButton(attachment.url)
                        Button("分析并预览") { model.selectedAttachment = attachment }
                    }
                }
                if roots.count > attachmentLimit { Button("继续显示附件目录（已显示 \(attachmentLimit) / \(roots.count)）") { attachmentLimit += 12 } }
            }
        }
        Color.clear.frame(height: 0)
            .onDisappear { model.cancel() }
            .onChange(of: account) { _, _ in attachmentLimit = 12 }
            .sheet(isPresented: $model.confirm) {
                VStack(alignment: .leading, spacing: 18) {
                    Text("确认专项清理").font(.title2.bold())
                    Text("共 \(model.selected.count) 项，约 \(Format.bytes(model.selectedBytes))。内容将移到废纸篓。缓存根目录保留；浏览历史和 Cookie 数据库文件会移走。请先退出对应软件。").foregroundStyle(.secondary)
                    ScrollView { VStack(alignment: .leading, spacing: 14) {
                        ForEach(model.selectedItems) { item in
                            Text(item.name).font(.headline)
                            Text(item.detail).font(.caption).foregroundStyle(.secondary)
                            ForEach(item.urls, id: \.path) { url in Text(url.path).font(.caption).textSelection(.enabled) }
                        }
                    } }.frame(maxHeight: 300)
                    HStack {
                        if model.busy { ProgressView().controlSize(.small) }
                        Spacer(); Button("取消") { model.confirm = false }.disabled(model.busy)
                        Button("移到废纸篓", role: .destructive) { Task { await model.remove() } }.buttonStyle(.borderedProminent).tint(CareTheme.accent).disabled(model.busy)
                    }
                }.padding(28).frame(width: 650).interactiveDismissDisabled(model.busy)
            }
            .sheet(item: $model.selectedAttachment) { root in AttachmentAnalysisSheet(root: root) }
            .alert("专项清理", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) { Button("知道了") { model.message = nil } } message: { Text(model.message ?? "") }
    }
}

struct AttachmentAnalysisSheet: View {
    let root: AttachmentRoot
    @Environment(\.dismiss) private var dismiss
    @StateObject private var analysis = AnalysisViewModel()
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack { Text(root.name).font(.title2.bold()); Spacer(); Button("关闭") { analysis.cancel(); dismiss() }.disabled(analysis.removing) }
            Text("请先退出微信 / QQ 再移动附件。下面列出最大的 500 个文件，默认不选中；不会处理聊天数据库。").foregroundStyle(.secondary)
            if analysis.running { HStack { ProgressView().controlSize(.small); Text(analysis.progressText); Spacer(); Button("停止") { analysis.cancel() } } }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(analysis.result?.files ?? []) { file in
                        AnalysisFileRow(file: file, selected: analysis.selected.contains(file.id), isPhoto: false) { analysis.toggle(file) }
                        Divider()
                    }
                }
            }.frame(minHeight: 300, maxHeight: 480)
            HStack {
                Text("已选 \(analysis.selected.count) 项 · \(Format.bytes(analysis.selectionBytes))").font(.headline)
                Spacer()
                Button("移动所选附件…") {
                    if NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == root.runningID }) { analysis.error = "请先退出对应聊天软件。" }
                    else { analysis.confirm = true }
                }.disabled(analysis.selected.isEmpty || analysis.removing)
            }
        }.padding(24).frame(width: 820)
        .task { analysis.protectedRunningIDs = [root.runningID]; analysis.minimumMB = 0; analysis.start(root.url) }
        .onDisappear { analysis.cancel() }
        .confirmationDialog("将选中的聊天附件移到废纸篓？", isPresented: $analysis.confirm, titleVisibility: .visible) {
            Button("移到废纸篓", role: .destructive) {
                if NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == root.runningID }) { analysis.error = "请先退出对应聊天软件。" }
                else { Task { await analysis.removeSelected() } }
            }
            Button("取消", role: .cancel) {}
        } message: { Text("这些附件可能无法再次下载。移动后，原聊天中的图片、视频或文件可能无法打开。") }
        .alert("聊天附件", isPresented: Binding(get: { analysis.error != nil }, set: { if !$0 { analysis.error = nil } })) { Button("知道了") { analysis.error = nil } } message: { Text(analysis.error ?? "") }
        .interactiveDismissDisabled(analysis.removing)
    }
}
