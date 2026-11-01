import SwiftUI
import AppKit
import MiniCareCore
import MiniCareUI

enum AppManagementTab: String, CaseIterable, Identifiable {
    case apps = "已安装", duplicates = "重复版本", orphans = "孤立残留", installers = "安装包", history = "操作记录"
    var id: String { rawValue }
}

struct AppMaintenancePage: View {
    var showHistory = false
    @State private var model = AppMaintenanceModel()
    @State private var tab = AppManagementTab.apps
    @State private var search = ""
    @State private var location = "全部位置"
    @State private var selected = Set<String>()
    @State private var expandedReceipt: UUID?
    private var filtered: [InstalledApp] {
        model.inventory.filter { app in
            let match = search.isEmpty || app.name.localizedCaseInsensitiveContains(search) || app.bundleID.localizedCaseInsensitiveContains(search) || app.url.path.localizedCaseInsensitiveContains(search)
            return match && (location == "全部位置" || (location == "外接硬盘" ? app.url.path.hasPrefix("/Volumes/") : !app.url.path.hasPrefix("/Volumes/")))
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            PageHeading(title: "应用管理", subtitle: "内外磁盘的软件、独占数据与可恢复的处理记录。")
            Picker("应用管理功能", selection: $tab) {
                ForEach(AppManagementTab.allCases) { item in Text(item.rawValue).tag(item) }
            }.pickerStyle(.segmented).labelsHidden()
            if model.loading || model.preparing || model.scanning {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(model.preparing ? "正在核实关联文件、容器与启动项…" : model.scanning ? model.status : "正在读取应用与记录…").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    if model.preparing || model.scanning { Button("取消") { model.cancel() } }
                }
            }
            switch tab {
            case .apps: installed
            case .duplicates: duplicates
            case .orphans: orphanFiles
            case .installers: installerFiles
            case .history: receipts
            }
        }
        .task { if showHistory { tab = .history }; await model.load() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("local.sean.MiniCare.showPage"))) { note in
            if note.object as? String == "apps-history" { tab = .history }
        }
        .onDisappear { model.cancel() }
        .onChange(of: tab) { _, _ in selected = []; model.discardScan(); model.releaseDetails(except: nil) }
        .onChange(of: expandedReceipt) { _, id in model.releaseDetails(except: id) }
        .task(id: model.historySearch) {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            await model.searchHistory()
        }
        .sheet(item: $model.plan) { value in MaintenancePreviewSheet(model: model, plan: value) }
        .alert("处理结果", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("知道了") { model.message = nil }
        } message: { Text(model.message ?? "") }
        .confirmationDialog("恢复所选记录中的文件？", isPresented: Binding(get: { model.restoreCandidate != nil }, set: { if !$0 { model.restoreCandidate = nil } }), titleVisibility: .visible) {
            if let receipt = model.restoreCandidate {
                Button("恢复到原位置") { Task { await model.restore(receipt) } }
            }
            Button("取消", role: .cancel) { model.restoreCandidate = nil }
        } message: { Text("只恢复仍在废纸篓且身份相同的文件，不覆盖原位置同名文件。外接硬盘需先连接；已清空的废纸篓无法恢复。启动代理恢复后保持停止，请按需启动原软件。") }
    }
    private var installed: some View {
        Group {
            Card {
                HStack {
                    TextField("搜索名称、标识或路径", text: $search).textFieldStyle(.roundedBorder)
                    Picker("安装位置", selection: $location) { ForEach(["全部位置", "内置磁盘", "外接硬盘"], id: \.self) { Text($0).tag($0) } }.frame(width: 145)
                    Button("刷新") { Task { await model.load(force: true) } }.disabled(model.loading || model.busy)
                    Button("添加位置…") { model.addFolder() }.disabled(model.loading || model.busy)
                }
                Text("包含 /Applications、个人应用程序、已挂载本地硬盘根目录及其 Applications 文件夹。根目录仅检查直接放置的软件；添加其他位置后检查三层，避免遍历整个工作盘。")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(model.customFolders, id: \.self) { path in
                    HStack { Text(path).font(.caption).textSelection(.enabled); Spacer(); Button("移除搜索位置") { model.removeFolder(path) }.font(.caption).disabled(model.loading) }
                }
                Text("卸载预览默认选中软件独占的关联数据；同标识副本、其他软件共用的数据及需要单独处理的组件会注明并保留。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !model.inventoryIssues.isEmpty {
                Card(title: "部分位置不可访问") {
                    ForEach(model.inventoryIssues) { issue in Text(issue.path + " · " + issue.message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                }
            }
            Card(title: "\(filtered.count) 个应用") {
                if filtered.isEmpty && !model.loading { Text("没有匹配的应用。可刷新或添加软件所在文件夹。").foregroundStyle(.secondary) }
                LazyVStack(spacing: 0) { ForEach(filtered) { app in ApplicationManagementRow(app: app, disabled: model.preparing || model.busy || model.scanning) { model.preview(app) }; Divider() } }
            }
        }
    }
    private var duplicates: some View {
        Group {
            Card {
                HStack { Text("按应用标识识别多个安装副本；版本从高到低排列。").font(.callout); Spacer(); Button("重新检查") { Task { await model.load(force: true) } }.disabled(model.loading) }
                Text("不同版本可能用于兼容或测试，不会自动删除。卸载一个副本时，其他同标识副本共用的设置和应用数据会保留。") .font(.caption).foregroundStyle(.secondary)
            }
            if model.duplicates.isEmpty && !model.loading { EmptyHint(icon: "square.on.square", title: "未发现重复安装", detail: "检测覆盖当前已挂载磁盘和已添加的应用搜索位置。") }
            ForEach(model.duplicates) { group in
                Card(title: "\(group.apps.first?.name ?? group.bundleID) · \(group.apps.count) 个副本") {
                    Text(group.bundleID).font(.caption).foregroundStyle(.secondary)
                    LazyVStack(spacing: 0) { ForEach(group.apps) { app in ApplicationManagementRow(app: app, disabled: model.preparing || model.busy, showMetadata: true) { model.preview(app) }; Divider() } }
                }
            }
        }
    }
    private var orphanFiles: some View {
        Group {
            Card {
                HStack { Text("检查已卸载软件可能留下的服务文件。").font(.headline); Spacer(); Button("扫描孤立残留") { selected = []; model.scanOrphans() }.disabled(model.scanning || model.loading || model.preparing) }
                Text("只比对明确的应用标识和当前已安装清单；离线磁盘或未加入搜索位置的软件可能被列为疑似残留。先连接所有软件盘并添加其他安装位置，再逐项核对。系统标识与已安装应用数据会排除，结果默认不勾选。") .font(.caption).foregroundStyle(.secondary)
            }
            scanResults(title: "预览处理残留")
        }
    }
    private var installerFiles: some View {
        Group {
            Card {
                HStack { Text("清理已用完的安装文件").font(.headline); Spacer(); Button("选择文件夹并扫描…") { selected = []; model.chooseInstallers() }.disabled(model.scanning || model.busy) }
                Text("识别 DMG、PKG、MPKG 与 XIP；不进入应用包，最多检查四层和 100,000 项，显示最多 1,000 个结果。挂载中的镜像保留。确认可重新下载后再处理。") .font(.caption).foregroundStyle(.secondary)
                if let root = model.installerRoot { Text(root.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            }
            scanResults(title: "预览清理安装包")
        }
    }
    @ViewBuilder private func scanResults(title: String) -> some View {
        if let scan = model.scan {
            Card(title: model.status) {
                if scan.entries.isEmpty { Text(scan.cancelled ? "扫描已取消。" : "没有发现可显示的项目。").foregroundStyle(.secondary) }
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(scan.entries) { entry in
                        HStack(alignment: .top, spacing: 12) {
                            Toggle("选择 \(entry.name)", isOn: Binding(get: { selected.contains(entry.id) }, set: { if $0 { selected.insert(entry.id) } else { selected.remove(entry.id) } })).labelsHidden().toggleStyle(.checkbox).disabled(entry.blocked != nil || scan.cancelled)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(entry.name).font(.headline)
                                Text(entry.url.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                Text(entry.blocked ?? entry.evidence).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(); Text(Format.bytes(entry.bytes)).monospacedDigit(); revealButton(entry.url)
                        }.padding(.vertical, 12)
                        Divider()
                    }
                }
                ForEach(scan.issues) { issue in Text(issue.path + "：" + issue.message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                HStack { Text("已选 \(selected.count) 项").font(.callout); Spacer(); Button(title) { model.previewScan(title, selected: selected) }.buttonStyle(.borderedProminent).disabled(selected.isEmpty || scan.cancelled || model.busy) }
            }
        } else if !model.scanning { Text("扫描按需执行；离开页面会取消任务。").font(.callout).foregroundStyle(.secondary) }
    }
    private var receipts: some View {
        Group {
            Card {
                HStack { Text("处理记录与恢复").font(.headline); Spacer(); Button("刷新记录") { Task { await model.load(force: true) } }.disabled(model.busy) }
                TextField("搜索操作名称、应用标识或记录说明", text: $model.historySearch).textFieldStyle(.roundedBorder)
                Text("按项记录原位置、废纸篓位置、保留项及失败原因。恢复不会覆盖同名文件；清空废纸篓或外接盘离线后，部分项目可能无法恢复。每次加载 30 条摘要，文件明细按需加载。") .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(model.historyIssues, id: \.self) { Text($0).font(.caption).foregroundStyle(.orange).textSelection(.enabled) }
            if !model.history.isEmpty { Button(model.hasMoreHistory ? "加载更多记录" : "已加载全部记录") { Task { await model.loadHistoryPage() } }.disabled(model.pagingHistory || !model.hasMoreHistory) }
            if model.history.isEmpty { EmptyHint(icon: "clock.arrow.circlepath", title: "还没有处理记录", detail: "通过应用管理确认执行的卸载、残留和安装包处理会记录在这里。") }
            ForEach(model.history) { receipt in
                Card {
                    if receipt.interrupted { MaintenanceOutcomeView(receipt: receipt) }
                    HStack {
                        VStack(alignment: .leading, spacing: 5) { Text(receipt.title).font(.headline); Text(receipt.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary) }
                        Spacer()
                        Text("移动 \(receipt.movedCount) · 已恢复 \(receipt.restoredCount)").font(.caption)
                        Button("查看明细") { expandedReceipt = expandedReceipt == receipt.id ? nil : receipt.id; if expandedReceipt != nil { Task { await model.loadDetail(receipt.id) } } }
                        Button("恢复…") { model.prepareRestore(receipt) }.disabled(model.busy || receipt.recoverableCount == 0)
                    }
                    if expandedReceipt == receipt.id {
                        ForEach(receipt.files) { file in
                            VStack(alignment: .leading, spacing: 3) {
                                Text((file.restored ? "已恢复 · " : "已移到废纸篓 · ") + file.originalPath).font(.caption).textSelection(.enabled)
                                if let trash = file.trashPath {
                                    HStack {
                                        Text(trash).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                                        Spacer()
                                        Button("恢复此项…") { model.prepareRestore(receipt, path: file.originalPath) }.disabled(model.busy || file.restored)
                                    }
                                }
                            }
                        }
                        if receipt.files.count < receipt.movedCount { Button("继续加载明细（已显示 \(receipt.files.count) / \(receipt.movedCount)）") { Task { await model.loadDetail(receipt.id, limit: receipt.files.count + 200) } } }
                        ForEach(Array(receipt.failures.enumerated()), id: \.offset) { _, text in Text("未完成 · " + text).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                        ForEach(Array(receipt.remaining.enumerated()), id: \.offset) { _, text in Text("保留 · " + text).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                        ForEach(Array(receipt.notes.enumerated()), id: \.offset) { _, text in Text(text).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                    }
                }
            }
        }
    }
}

private struct ApplicationManagementRow: View {
    let app: InstalledApp
    let disabled: Bool
    var showMetadata = false
    @State private var metadata: ApplicationMetadata?
    @State private var icon: NSImage?
    let preview: () -> Void
    var body: some View {
        HStack(spacing: 13) {
            Group { if let icon { Image(nsImage: icon).resizable().interpolation(.high) } else { Image(systemName: "app") } }.frame(width: 38, height: 38)
            VStack(alignment: .leading, spacing: 5) {
                HStack { Text(app.name).font(.headline); Text(app.version).font(.caption).foregroundStyle(.secondary) }
                Text(app.url.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                if showMetadata {
                    Text(metadata?.signing ?? "读取签名元数据…").font(.caption2).foregroundStyle(.secondary)
                    Text(metadata?.lastUsed.map { "最近使用（系统索引）：" + $0.formatted() } ?? "系统索引未提供最近使用时间").font(.caption2).foregroundStyle(.secondary)
                    Text("签名字段用于对照，不代表已经完成签名有效性审计。").font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer(); revealButton(app.url)
            Button("卸载预览", action: preview).disabled(disabled)
        }.padding(.vertical, 12)
        .task(id: app.id) {
            icon = NSWorkspace.shared.icon(forFile: app.url.path)
            if showMetadata { metadata = await ApplicationMetadataCache.shared.metadata(app.url) }
        }
    }
}
