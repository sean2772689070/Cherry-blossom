import SwiftUI
import AppKit
import MiniCareCore
import MiniCareUI
import CherryToolsCore
import CNativeSensors
import UniformTypeIdentifiers

private struct LocalHealthCheck: Codable, Identifiable, Sendable {
    var id: String { title }
    let title: String
    let state: String
    let detail: String
}
private struct LocalHealthReport: Codable, Sendable {
    let created: Date
    let version: String
    let operatingSystem: String
    let checks: [LocalHealthCheck]
    let frontendFootprintBytes: UInt64
    let sampleAgeSeconds: Double?
    let helperMilliseconds: Double
    let scope: String
}
struct LocalDiagnosticsView: View {
    @State private var checks: [LocalHealthCheck] = []
    @State private var report: LocalHealthReport?
    @State private var loading = false
    @State private var message: String?
    var body: some View {
        Card(title: "本机诊断与报告") {
            Text("按需检查数据时效、配置、助手与组件文件；不扫描用户文件，不上传信息。导出包含下面的检查结果与资源读数，不含文件列表、账号和密码。").font(.caption).foregroundStyle(.secondary)
            ForEach(checks) { check in
                HStack(alignment: .top) {
                    Text(check.title).frame(width: 105, alignment: .leading)
                    VStack(alignment: .leading, spacing: 4) { Text(check.state).fontWeight(.medium); Text(check.detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                    Spacer()
                }.font(.callout)
            }
            if let report { Text("前台当前 footprint：\(Format.memory(report.frontendFootprintBytes))；助手往返 \(report.helperMilliseconds, specifier: "%.1f") ms。一次检查不等于长期稳定性验收。").font(.caption).foregroundStyle(.secondary) }
            HStack {
                if loading { ProgressView().controlSize(.small) }
                Spacer()
                Button("运行只读检查") { Task { await run() } }.disabled(loading)
                Button("导出报告…") { export() }.disabled(report == nil || loading)
            }
        }
        .alert("本机诊断", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) { Button("知道了") { message = nil } } message: { Text(message ?? "") }
    }
    private func run() async {
        guard !loading else { return }; loading = true
        defer { loading = false }
        let values = await Task.detached(priority: .utility) { () -> (MachineSnapshot?, PrivilegedResult, Double, [String]) in
            let snapshot = MonitorIPC.fetch(), start = ProcessInfo.processInfo.systemUptime
            let helper = HelperInstaller.installationSupported ? PrivilegedOperations.request("STATUS") : PrivilegedResult(ok: false, message: HelperInstaller.unavailableReason, raw: "")
            let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
            let issues = [ConfigurationFile.load(MonitorSettings.self, at: MonitorSettings.preferencesURL).issue,
                          ConfigurationFile.load(FanPreferences.self, at: FanPreferences.file).issue,
                          ToolConfigurationFile.load(CompanionSettings.self, at: CompanionSettings.fileURL).issue,
                          ToolConfigurationFile.load(FinderToolsConfiguration.self, at: FinderToolsConfiguration.fileURL).issue].compactMap { $0 }
            return (snapshot, helper, elapsed, issues)
        }.value
        let snapshot = values.0, age = snapshot.map { max(0, Date().timeIntervalSince($0.updated)) }
        checks = [LocalHealthCheck(title: "菜单栏数据", state: snapshot?.monitorPaused == true ? "指标采样暂停" : age.map { $0 < 15 ? "已连接" : "快照过期" } ?? "未连接", detail: age.map { "最近读数距今 \(Int($0)) 秒；暂停时风扇心跳仍独立工作" } ?? "请检查菜单栏组件与登录项"),
                  LocalHealthCheck(title: "权限助手", state: values.1.ok ? "已连接" : HelperInstaller.installationSupported ? "未就绪" : "当前构建只读", detail: FanStatus(values.1.raw).map { "协议 \($0.version) · \($0.controller) · \($0.reasonText)" } ?? values.1.message),
                  LocalHealthCheck(title: "配置读取", state: values.3.isEmpty ? "通过" : "需要处理", detail: values.3.isEmpty ? "监控、风扇、鼠标与访达配置可读取；首次安装可使用默认值" : values.3.joined(separator: "；")),
                  LocalHealthCheck(title: "登录恢复", state: MonitorLifecycle.loginStatus, detail: "启用后由系统在登录时启动独立监控"),
                  LocalHealthCheck(title: "归档组件", state: FileManager.default.isExecutableFile(atPath: SevenZipCodec.executable.path) ? "组件存在" : "组件缺失", detail: "此检查不运行归档任务；格式兼容性由合成回归另行验证")]
        report = LocalHealthReport(created: Date(), version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版", operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString, checks: checks, frontendFootprintBytes: mc_physical_footprint(), sampleAgeSeconds: age, helperMilliseconds: values.2, scope: "按需只读检查；没有执行重启、睡眠、过温、清理或长期压力测试")
    }
    private func export() {
        guard let report else { return }
        let picker = NSSavePanel(); picker.allowedContentTypes = [.json]; picker.nameFieldStringValue = "Cherry-blossom-本机诊断.json"
        guard picker.runModal() == .OK, let url = picker.url else { return }
        do { let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601; try encoder.encode(report).write(to: url, options: .atomic) }
        catch { message = error.localizedDescription }
    }
}
