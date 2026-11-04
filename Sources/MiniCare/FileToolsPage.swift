import MiniCareUI
import SwiftUI
import QuickLook
import MiniCareCore

struct FileToolsPage: View {
    @StateObject private var model = AnalysisViewModel()
    @State private var comparison: FileGroup?
    var body: some View {
        PageHeading(title: "文件整理", subtitle: "大文件、旧文件、内容重复与相似照片，按需扫描。")
        CareNotice(message: $model.error)
        Card {
            Picker("扫描方式", selection: $model.mode) {
                ForEach(AnalysisMode.allCases) { mode in Text(mode.rawValue).tag(mode) }
            }.pickerStyle(.segmented).disabled(model.running || model.removing)
            if model.mode == .large || model.mode == .old {
                HStack {
                    Picker("最小体积", selection: $model.minimumMB) {
                        Text("10 MB").tag(10); Text("100 MB").tag(100); Text("500 MB").tag(500); Text("1 GB").tag(1000)
                    }
                    if model.mode == .old {
                        Picker("最后修改早于", selection: $model.oldDays) {
                            Text("90 天").tag(90); Text("180 天").tag(180); Text("1 年").tag(365)
                        }
                    }
                }.disabled(model.running || model.removing)
            }
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.root?.path ?? "选择一个文件夹开始").font(.headline).textSelection(.enabled)
                    Text(explanation).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.running { Button("停止扫描") { model.cancel() } }
                else { Button("选择目录扫描") { model.choose() }.buttonStyle(.borderedProminent).disabled(model.removing) }
            }
            if model.running {
                HStack { ProgressView().controlSize(.small); Text(model.progressText).font(.callout).foregroundStyle(.secondary) }
            }
        }
        .sheet(item: $comparison) { PhotoComparisonSheet(group: $0) }
        .onChange(of: model.mode) { _, _ in model.reset() }
        .onChange(of: model.minimumMB) { _, _ in model.reset() }
        .onChange(of: model.oldDays) { _, _ in model.reset() }
        .onDisappear { model.cancel() }
        if let receipt = model.receipt { MaintenanceOutcomeView(receipt: receipt) }
        if let result = model.result {
            Card {
                HStack {
                    Text("检查了 \(result.visited.formatted()) 个文件 · 跳过 \(result.skipped) 项").font(.callout)
                    Spacer()
                    Text("已选 \(model.selected.count) 项 · \(Format.bytes(model.selectionBytes))").font(.headline)
                }
                if result.cancelled { Text("扫描已停止；当前结果不完整。").foregroundStyle(.secondary) }
                if result.limited { Text("已达到本批结果或比较上限；相似照片可能有漏检，请逐张核对。").foregroundStyle(.secondary) }
                if result.nextPhotoPage != nil && !result.cancelled {
                    Text("每批最多2,000张，与上一批末尾64张交叉比较；远距离跨批相似照片仍可能漏检。下一批会替换当前结果，请先完成本批核对。").font(.caption).foregroundStyle(.secondary)
                    Button("继续分析下一批照片") { model.continuePhotos() }.disabled(model.running || model.removing)
                }
                HStack {
                    Button("取消所有选择") { model.selected = [] }.disabled(model.removing)
                    Spacer()
                    Button("预览所选文件") { model.confirm = true }.buttonStyle(.borderedProminent).disabled(model.selected.isEmpty || model.removing)
                }
            }
            if result.files.isEmpty && result.groups.isEmpty {
                EmptyHint(icon: "checkmark.circle", title: "没有符合条件的结果", detail: "可以更换目录或调整扫描条件。")
            }
            if !result.files.isEmpty {
                Card(title: "\(result.files.count) 个文件 · 最多显示 500 项") {
                    LazyVStack(spacing: 0) {
                        ForEach(result.files) { file in
                            AnalysisFileRow(file: file, selected: model.selected.contains(file.id), isPhoto: false) { model.toggle(file) }
                            Divider()
                        }
                    }
                }
            }
            ForEach(result.groups) { group in
                Card(title: "\(group.files.count) 个\(model.mode == .photos ? "相似照片" : "相同内容文件")") {
                    Text(group.evidence).font(.caption).foregroundStyle(.secondary)
                    let keepers = group.files.filter { !model.selected.contains($0.id) }
                    Text("当前保留 \(keepers.count) 个：" + keepers.prefix(3).map(\.name).joined(separator: "、")).font(.caption).foregroundStyle(.secondary)
                    if model.mode == .photos { Button("并排查看照片与原始尺寸") { comparison = group } }
                    else { Text("本组最多可移走的逻辑大小约 " + Format.bytes(group.files.dropFirst().reduce(0) { $0 + $1.identity.bytes }) + "；不等于实际释放量").font(.caption).foregroundStyle(.secondary) }
                    LazyVStack(spacing: 0) {
                        ForEach(group.files) { file in
                            AnalysisFileRow(file: file, selected: model.selected.contains(file.id), isPhoto: model.mode == .photos) { model.toggle(file, group: group) }
                            Divider()
                        }
                    }
                    Text("至少保留一个。默认不选择任何文件。").font(.caption).foregroundStyle(.secondary)
                }
            }
        } else if !model.running {
            EmptyHint(icon: "doc.text.magnifyingglass", title: "选择范围，按需整理", detail: "扫描跳过应用包、照片图库、符号链接和其他卷。不会自动删除扫描结果。")
        }
        Color.clear.frame(height: 0)
            .sheet(isPresented: $model.confirm) {
                VStack(alignment: .leading, spacing: 18) {
                    Text("确认移动所选文件").font(.title2.bold())
                    Text("已选 \(model.selected.count) 个文件，约 \(Format.bytes(model.selectionBytes))。操作会移动到废纸篓，清空废纸篓后释放空间。旧文件并不代表不再需要；相似照片也不代表内容相同，请先核对。").foregroundStyle(.secondary)
                    ScrollView { LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(model.selection) { file in Text(file.url.path).font(.caption).textSelection(.enabled) }
                    } }.frame(maxHeight: 260)
                    HStack {
                        if model.removing { ProgressView().controlSize(.small) }
                        Spacer()
                        Button("取消") { model.confirm = false }.disabled(model.removing)
                        Button("移到废纸篓", role: .destructive) { Task { await model.removeSelected() } }.buttonStyle(.borderedProminent).tint(CareTheme.accent).disabled(model.removing)
                    }
                }.padding(28).frame(width: 650).interactiveDismissDisabled(model.removing)
            }
    }
    private var explanation: String {
        switch model.mode {
        case .large: "按体积排序，最多显示 500 个文件。"
        case .old: "按最后修改时间从早到晚排序，最多显示 500 项；旧文件仍可能是重要资料。"
        case .duplicates: "磁盘索引 → 大小分组 → 首尾摘要 → 完整 SHA-256 校验；硬链接只计一次。"
        case .photos: "每批最多分析 2,000 张，可继续下一批；感知摘要筛选后使用 Apple Vision 复核，结果需要人工判断。"
        }
    }
}

struct AnalysisFileRow: View {
    let file: AnalysisFile
    let selected: Bool
    let isPhoto: Bool
    let toggle: () -> Void
    @State private var preview: URL?
    var body: some View {
        HStack(spacing: 12) {
            Toggle("选择 \(file.name)", isOn: Binding(get: { selected }, set: { _ in toggle() })).labelsHidden().toggleStyle(.checkbox)
            if isPhoto { PhotoThumbnail(file: file) }
            VStack(alignment: .leading, spacing: 5) {
                Text(file.name).font(.callout.weight(.medium)).lineLimit(1)
                Text(file.url.path).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Text("最后修改 \(file.modified.formatted(date: .abbreviated, time: .omitted))").font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Text(Format.bytes(file.identity.bytes)).monospacedDigit().font(.callout)
            Button { preview = file.url } label: { Image(systemName: "eye") }.buttonStyle(.borderless).help("快速预览")
            revealButton(file.url)
        }.padding(.vertical, 10)
        .quickLookPreview($preview)
    }
}

struct PhotoThumbnail: View {
    let file: AnalysisFile
    @State private var image: NSImage?
    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().scaledToFit() }
            else { Image(systemName: "photo").foregroundStyle(.secondary) }
        }.frame(width: 72, height: 56).background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
        .task(id: file.id) {
            let cg = await PhotoPreviewCache.shared.image(file, maxSize: 144)
            guard !Task.isCancelled else { return }
            image = cg.map { NSImage(cgImage: $0, size: .zero) }
        }
    }
}
