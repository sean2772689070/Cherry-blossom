import MiniCareCore
import SwiftUI
import Charts
import AppKit
import MiniCareUI

enum Page: String, CaseIterable, Identifiable {
    case overview = "本机概览", fans = "风扇与散热", storage = "空间分析", files = "文件整理", cleanup = "垃圾清理", apps = "应用管理", startup = "启动项", development = "开发环境", privacy = "隐私与专项", custom = "本机定制", finder = "访达工具", input = "鼠标滚动", archives = "压缩与解压"
    static func route(_ name: String) -> Page {
        switch name {
        case "fans": .fans
        case "settings": .custom
        case "cleanup": .cleanup
        case "files": .files
        case "apps", "apps-history": .apps
        case "storage": .storage
        case "startup": .startup
        case "development": .development
        case "privacy": .privacy
        case "archives": .archives
        case "finder": .finder
        case "input": .input
        default: .overview
        }
    }
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .fans: "fan"
        case .overview: "square.grid.2x2"
        case .storage: "externaldrive"
        case .files: "doc.on.doc"
        case .cleanup: "sparkles"
        case .apps: "app.badge"
        case .startup: "power"
        case .development: "terminal"
        case .privacy: "hand.raised"
        case .custom: "slider.horizontal.3"
        case .finder: "folder.badge.gearshape"
        case .input: "cursorarrow.motionlines"
        case .archives: "doc.zipper"
        }
    }
}

struct DashboardView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var developmentOperations = DevelopmentOperationsModel.shared
    @State private var page: Page? = {
        if CommandLine.arguments.contains("--settings") { return .custom }
        if let index = CommandLine.arguments.firstIndex(of: "--page"), CommandLine.arguments.indices.contains(index + 1) { return Page.route(CommandLine.arguments[index + 1]) }
        return .overview
    }()
    @State private var showMaintenanceHistory = false
    @State private var navigationQuery = ""
    private let groups: [(String, [Page])] = [
        ("监控", [.overview, .fans]),
        ("存储", [.storage, .files, .cleanup, .privacy]),
        ("应用与开发", [.apps, .startup, .development]),
        ("效率工具", [.finder, .input, .archives]),
        ("偏好设置", [.custom])
    ]
    var body: some View {
        NavigationSplitView {
            List(selection: $page) {
                ForEach(groups, id: \.0) { group in
                    let items = group.1.filter { navigationQuery.isEmpty || $0.rawValue.localizedCaseInsensitiveContains(navigationQuery) }
                    if !items.isEmpty {
                        Section(group.0) {
                            ForEach(items) { item in
                                Label(item.rawValue, systemImage: item.icon).tag(item)
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .overlay {
                if !navigationQuery.isEmpty && !Page.allCases.contains(where: { $0.rawValue.localizedCaseInsensitiveContains(navigationQuery) }) {
                    VStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").font(.title2).accessibilityHidden(true)
                        Text("没有匹配的功能").font(.callout)
                        Button("清除搜索") { navigationQuery = "" }.buttonStyle(.borderless)
                    }.foregroundStyle(.secondary).padding(16)
                }
            }
            .searchable(text: $navigationQuery, prompt: "查找功能")
            .navigationTitle("Cherry blossom")
            .navigationSplitViewColumnWidth(min: 190, ideal: 215, max: 270)
            .safeAreaInset(edge: .bottom) {
                if developmentOperations.activeCount > 0 {
                    Button { page = .development } label: {
                        Label("\(developmentOperations.activeCount) 项后台任务", systemImage: "arrow.down.circle")
                            .font(.callout).frame(maxWidth: .infinity).padding(12)
                    }.buttonStyle(.plain).background(.bar)
                }
            }
        } detail: {
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    switch page ?? .overview {
                    case .overview: OverviewPage()
                    case .fans: FanControlPage()
                    case .storage: StoragePage()
                    case .files: FileToolsPage()
                    case .cleanup: SafeJunkPage()
                    case .apps: AppMaintenancePage(showHistory: showMaintenanceHistory)
                    case .startup: StartupPage()
                    case .development: DeveloperEnvironmentsPage()
                    case .privacy: TargetedCleanupPage()
                    case .custom: CustomPage()
                    case .finder: FinderToolsPage()
                    case .input: InputToolsPage()
                    case .archives: BackgroundToolsPage(kind:"archives")
                    }
                }.padding(26).frame(maxWidth: 1200, alignment: .leading)
            }.background(CareTheme.canvas).id(page)
            .navigationTitle((page ?? .overview).rawValue)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    if developmentOperations.activeCount > 0 {
                        Button { page = .development } label: { Label("后台任务", systemImage: "arrow.down.circle") }
                            .help("查看开发环境后台任务")
                    }
                    Button {
                        DistributedNotificationCenter.default().postNotificationName(Notification.Name("local.sean.MiniCare.showQuickPanel"), object: nil, userInfo: nil, deliverImmediately: true)
                    } label: { Label("快速面板", systemImage: "menubar.rectangle") }
                    .help("打开快速面板")
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("local.sean.MiniCare.developmentReview"))) { _ in
                if page == .development { proxy.scrollTo("development-review", anchor: .top) }
            }
            }
        }
        .tint(CareTheme.accent)
        .task { developmentOperations.start() }
        .onAppear { model.telemetryVisible = page == .overview || page == .fans }
        .onChange(of: page) { _, value in
            if value != .apps { showMaintenanceHistory = false }
            model.telemetryVisible = value == .overview || value == .fans
            if value == .custom { Task { await model.refresh() } }
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("local.sean.MiniCare.showPage"))) { note in
            if let route = note.object as? String {
                showMaintenanceHistory = route == "apps-history"
                if route == "details" || route == "overview" { model.showHardwareDetails = route == "details" }
                page = Page.route(route)
            }
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("local.sean.MiniCare.showSettings"))) { _ in page = .custom }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if model.message != nil { CareNotice(message: $model.message).padding(12).background(.bar) }
        }
    }
}

struct MetricCard: View {
    let title: String
    let value: String
    let detail: String
    let icon: String
    let color: Color
    var body: some View {
        Card {
            HStack(spacing: 9) { CareSymbol(icon); Text(title).font(.callout.weight(.medium)).foregroundStyle(.secondary) }
            Text(value).font(.system(size: 28, weight: .semibold, design: .default)).monospacedDigit().minimumScaleFactor(0.65).lineLimit(1)
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2).frame(height: 30, alignment: .topLeading)
        }
    }
}

struct VolumeCard: View {
    let volume: VolumeInfo
    let rate: DiskRate?
    var body: some View {
        Card {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: volume.external ? "externaldrive.fill" : "internaldrive.fill").font(.largeTitle).foregroundStyle(volume.external ? CareTheme.accent : CareTheme.accent)
                VStack(alignment: .leading, spacing: 5) {
                    Text(volume.name).font(.headline)
                    Text("\(volume.external ? "外接" : "内置") · \(volume.connection) · \(Format.bytes(volume.total))").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 5) {
                    Text("可用 \(Format.bytes(volume.free))").font(.headline).foregroundStyle(volume.free < 20_000_000_000 ? CareTheme.secondarySeries : CareTheme.accent)
                    Button("在访达中打开") { NSWorkspace.shared.open(URL(fileURLWithPath: volume.path)) }.buttonStyle(.plain).foregroundStyle(CareTheme.accent).font(.caption)
                }
            }
            if let container = volume.containerID { Text("APFS 容器 \(container) · 多个卷共享容量，请勿相加；读写速率属于物理设备 \(volume.physicalDisk)").font(.caption2).foregroundStyle(.secondary) }
            ProgressView(value: min(1, max(0, volume.usedFraction))).tint(volume.external ? CareTheme.accent : CareTheme.accent)
            if let rate {
                HStack(spacing: 20) {
                    Label(Format.rate(rate.read), systemImage: "arrow.down").monospacedDigit()
                    Label(Format.rate(rate.write), systemImage: "arrow.up").monospacedDigit()
                    Spacer()
                    Text("本次连接 I/O 错误：\(rate.readErrors + rate.writeErrors)")
                }.font(.caption).foregroundStyle(.secondary)
            }
            Text(volume.external ? "温度与寿命：当前 USB 连接未提供 SMART 数据。I/O 错误计数不代表完整健康状况。" : "系统 SMART：\(volume.smart == "Verified" ? "已验证" : volume.smart)。温度与磨损尚未接入。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct StoragePage: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        PageHeading(title: "空间分析", subtitle: "找出内置盘和外接盘里最占空间的文件与目录。")
        Card {
            HStack {
                VStack(alignment: .leading, spacing: 7) {
                    Text(model.scanRoot?.path ?? "选择要分析的文件夹").font(.headline).textSelection(.enabled)
                    Text("包含隐藏文件；跳过符号链接、其他卷和无法访问的项目。扫描不会修改文件。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.scanning { Button("停止扫描") { model.cancelScan() } }
                else { Button("选择文件夹") { model.chooseFolder() }.buttonStyle(.borderedProminent) }
            }
            HStack {
                Button("分析下载目录") { model.startScan(FileServices.home.appendingPathComponent("Downloads")) }
                if let codeDirectory = LocalPaths.current.externalCodeURL, FileServices.isPlainDirectory(codeDirectory) {
                    Button("分析外接盘代码目录") { model.startScan(codeDirectory) }
                }
            }.disabled(model.scanning)
            if model.scanning { HStack { ProgressView().controlSize(.small); Text(model.scanProgress).foregroundStyle(.secondary) } }
        }
        if let root = model.scanRoot, root.path != "/" { Button("分析上一级目录") { model.startScan(root.deletingLastPathComponent()) }.disabled(model.scanning) }
        if let result = model.spaceResult {
            if !result.issues.isEmpty { DisclosureGroup("无法读取的项目（最多显示 8 个示例）") { ForEach(result.issues, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) } } }
            HStack(spacing: 16) {
                MetricCard(title: "已统计文件占用", value: Format.bytes(result.total), detail: "APFS 共享块可能影响实际可释放空间", icon: "chart.pie", color: CareTheme.accent)
                MetricCard(title: "已读取文件", value: result.count.formatted(), detail: "跳过 \(result.skipped) 项\(result.cancelled ? " · 已停止，结果不完整" : "")", icon: "doc.on.doc", color: CareTheme.secondarySeries)
            }
            if !result.folders.isEmpty {
                Card(title: "一级目录占用 · 共 \(result.folderCount) 项，显示前 100 项") {
                    ForEach(result.folders) { file in
                        VStack(alignment: .leading, spacing: 7) {
                            HStack { Text(file.name).lineLimit(1); Spacer(); Text(Format.bytes(file.size)).monospacedDigit(); Button("继续分析") { model.startScan(file.url) }.disabled(model.scanning); revealButton(file.url) }
                            ProgressView(value: result.total > 0 ? Double(file.size) / Double(result.total) : 0).tint(CareTheme.accent)
                        }
                    }
                }
            }
            Card(title: "最大的文件 · 前 100 项") {
                if result.files.isEmpty { Text("没有读取到普通文件。").foregroundStyle(.secondary) }
                ForEach(result.files) { file in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) { Text(file.name).lineLimit(1); Text(file.url.path).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                        Spacer(); Text(Format.bytes(file.size)).monospacedDigit(); revealButton(file.url)
                    }
                    if file.id != result.files.last?.id { Divider() }
                }
            }
        } else if !model.scanning { EmptyHint(icon: "folder.badge.magnifyingglass", title: "从你关心的目录开始", detail: "内置盘空间较小，可以先检查下载目录；外接盘可以先检查开发项目。") }
        Color.clear.frame(height: 0).onDisappear { model.cancelScan() }
    }
}

func revealButton(_ url: URL) -> some View {
    Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Image(systemName: "folder") }
        .help("在访达中显示").accessibilityLabel("在访达中显示 \(url.lastPathComponent)")
}



struct CustomPage: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        PageHeading(title: "本机定制", subtitle: "监控显示、后台运行、权限与本机诊断。")
        MonitorSettingsView()
        FeatureReadinessView()
        LocalDiagnosticsView()
        Card(title: "运行设置") {
            Toggle("主面板持续显示监控数据", isOn: $model.monitoring)
            Text("主面板通过本机 IPC 读取菜单栏进程已采集的数据。暂停菜单栏监控请使用状态栏菜单。")
                .font(.caption).foregroundStyle(.secondary)
        }
        Card(title: "针对这台 Mac 的适配") {
            customRow("cpu", "Apple Silicon 原生", "为 arm64 构建，直接使用系统统计接口。")
            customRow("internaldrive", "内置盘空间关注", "根据实际系统盘容量显示可用空间与占用比例。")
            customRow("externaldrive", "外接工作盘", "动态识别设备编号；显示容量和读写速率，支持外接盘应用发现与代码目录分析。")
            customRow("hammer", "开发工具缓存", "根据本机已存在的开发缓存生成可选清理列表。")
        }
        Card(title: "数据与权限") {
            Text("内存占用 = 应用内存 + 有线内存 + 压缩内存；文件缓存另列。网络使用系统 64 位接口计数，合计 en 接口，排除 VPN 虚拟接口。磁盘占用受 APFS 共享块、快照和权限影响。")
            Text("CPU 温度与风扇监测使用 SMC；自定义风扇写入由签名权限助手执行，目标最高 4200 RPM。GPU 使用率来自系统图形驱动。外接 USB 桥接未开放 SMART，其温度和 SSD 寿命尚无法读取。")
            Text("扫描在本机执行；操作记录保存原位置、废纸篓位置、处理结果和恢复状态。清空废纸篓后相关文件无法恢复。受保护目录按需在系统设置中授权。")
            Button("打开完全磁盘访问权限设置") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
            }
        }.font(.callout)
        Text("Cherry blossom \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版")").font(.caption).foregroundStyle(.secondary)
    }
    private func customRow(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).foregroundStyle(CareTheme.accent).frame(width: 24)
            VStack(alignment: .leading, spacing: 5) { Text(title).font(.headline); Text(detail).font(.callout).foregroundStyle(.secondary) }
        }.padding(.vertical, 4)
    }
}

struct EmptyHint: View {
    let icon: String
    let title: String
    let detail: String
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 40, weight: .light)).foregroundStyle(CareTheme.accent)
            Text(title).font(.title3.bold())
            Text(detail).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 480)
        }.frame(maxWidth: .infinity).padding(.vertical, 65)
    }
}

