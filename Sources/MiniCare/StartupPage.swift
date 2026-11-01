import SwiftUI
import AppKit
import ServiceManagement
import MiniCareCore
import MiniCareUI

struct StartupEntry: Identifiable, Sendable {
    var id: String { url.path }
    let name: String
    let program: String
    let url: URL
    let userManaged: Bool
    let disabled: Bool
    let loaded: Bool?
    var domain: String { url.path.hasPrefix("/Library/LaunchDaemons/") ? "system" : "gui/\(getuid())" }
    let identity: FileIdentity
}

enum StartupService {
    static let userRoot = FileServices.home.appendingPathComponent("Library/LaunchAgents")
    static let disabledRoot = FileServices.home.appendingPathComponent("Library/Application Support/MiniCare/DisabledLaunchAgents")
    static func entries() -> [StartupEntry] {
        func loadedLabels(_ domain: String) -> Set<String>? {
            guard let data = SystemCommand.data("/bin/launchctl", ["print", domain], timeout: 3, outputLimit: 2 * 1024 * 1024), let text = String(data: data, encoding: .utf8) else { return nil }
            var inServices = false, labels = Set<String>()
            for line in text.split(separator: "\n") {
                let value = line.trimmingCharacters(in: .whitespaces)
                if value == "services = {" { inServices = true; continue }
                if inServices && value == "}" { break }
                guard inServices else { continue }
                let columns = value.split(whereSeparator: { $0.isWhitespace })
                if columns.count == 3, Int(columns[0]) != nil { labels.insert(String(columns[2])) }
            }
            return inServices ? labels : nil
        }
        let gui = loadedLabels("gui/\(getuid())"), system = loadedLabels("system")
        let roots: [(URL, Bool, Bool)] = [(userRoot, true, false), (disabledRoot, true, true), (URL(fileURLWithPath: "/Library/LaunchAgents"), false, false), (URL(fileURLWithPath: "/Library/LaunchDaemons"), false, false)]
        var results: [StartupEntry] = []
        for (root, user, disabled) in roots {
            let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.pathExtension == "plist" {
                guard let identity = FileIdentity(file), let data = try? ConfigurationFile.read(file, limit: 1024 * 1024), let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any], FileIdentity(file) == identity else { continue }
                let label = values["Label"] as? String ?? file.deletingPathExtension().lastPathComponent
                let program = values["Program"] as? String ?? (values["ProgramArguments"] as? [String])?.first ?? "未提供程序路径"
                results.append(StartupEntry(name: label, program: program, url: file, userManaged: user && !label.hasPrefix("local.sean.MiniCare"), disabled: disabled, loaded: disabled ? false : (root.path == "/Library/LaunchDaemons" ? system : gui).map { $0.contains(label) }, identity: identity))
            }
        }
        return results.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func toggle(_ entry: StartupEntry) throws {
        guard entry.userManaged, !entry.name.hasPrefix("local.sean.MiniCare"),
              entry.url.pathExtension == "plist", entry.url.path == entry.url.resolvingSymlinksInPath().standardizedFileURL.path,
              entry.url.deletingLastPathComponent().standardizedFileURL.path == (entry.disabled ? disabledRoot : userRoot).standardizedFileURL.path,
              let identity = FileIdentity(entry.url), identity == entry.identity else { throw AnalysisError("启动项路径已变化，请刷新列表。") }
        guard entry.disabled || entry.loaded != nil else { throw AnalysisError("无法确认启动项加载状态，请刷新或使用系统设置管理。") }
        let source = entry.url
        let targetRoot = entry.disabled ? userRoot : disabledRoot
        try FileManager.default.createDirectory(at: targetRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard targetRoot.path == targetRoot.resolvingSymlinksInPath().standardizedFileURL.path else { throw AnalysisError("启动项目录不可为链接。") }
        let target = targetRoot.appendingPathComponent(source.lastPathComponent)
        guard !FileManager.default.fileExists(atPath: target.path), FileIdentity(source) == identity else { throw AnalysisError("目标存在同名项目或原文件已变化。") }
        if !entry.disabled && entry.loaded == true {
            guard SystemCommand.data("/bin/launchctl", ["bootout", "gui/\(getuid())", source.path]) != nil else {
                throw AnalysisError("系统未允许停止此启动项，请在系统设置或原应用中管理。")
            }
        }
        do { try FileManager.default.moveItem(at: source, to: target) }
        catch {
            if !entry.disabled && entry.loaded == true { _ = SystemCommand.data("/bin/launchctl", ["bootstrap", "gui/\(getuid())", source.path]) }
            throw error
        }
        if entry.disabled {
            if SystemCommand.data("/bin/launchctl", ["bootstrap", "gui/\(getuid())", target.path]) == nil {
                try? FileManager.default.moveItem(at: target, to: source)
                throw AnalysisError("系统未允许加载此项目，已尝试恢复为禁用状态。")
            }
        }
    }
}

struct StartupPage: View {
    @State private var entries: [StartupEntry] = []
    @State private var loading = false
    @State private var pending: StartupEntry?
    @State private var message: String?
    var body: some View {
        PageHeading(title: "启动项管理", subtitle: "查看启动代理与系统后台服务，按来源管理。")
        Card {
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text("登录项与后台项目").font(.headline)
                    Text("应用注册的登录项与系统后台服务由 macOS 统一管理；用户 LaunchAgents 可以在这里停用和恢复。停用会立即停止对应用户代理。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("系统登录项设置") { SMAppService.openSystemSettingsLoginItems() }
                Button("刷新") { refresh() }.disabled(loading)
            }
            if loading { ProgressView().controlSize(.small) }
        }
        Card(title: "\(entries.count) 个代理配置") {
            LazyVStack(spacing: 0) {
                ForEach(entries) { entry in
                    HStack(alignment: .top) {
                        Image(systemName: entry.disabled ? "pause.circle" : "gearshape.2").foregroundStyle(entry.disabled ? CareTheme.secondarySeries : CareTheme.accent)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(entry.name).font(.headline).textSelection(.enabled)
                            Text(entry.program).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            Text("\(entry.disabled ? "已停用" : entry.loaded == true ? "当前已加载" : entry.loaded == false ? "已安装配置 · 未加载" : "加载状态未知") · \(entry.domain) · \(entry.url.path)").font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        Spacer(); revealButton(entry.url)
                        if entry.userManaged {
                            Button(entry.disabled ? "恢复" : "停用") { pending = entry }.disabled(loading)
                        } else { Text("系统/原应用管理").font(.caption).foregroundStyle(.secondary) }
                    }.padding(.vertical, 12)
                    Divider()
                }
            }
        }
        .task { refresh() }
        .confirmationDialog(pending.map { "\($0.disabled ? "恢复" : "停用") \($0.name)？" } ?? "管理启动项", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), titleVisibility: .visible) {
            if let entry = pending {
                Button(entry.disabled ? "恢复并加载" : "停止并停用", role: entry.disabled ? nil : .destructive) {
                    loading = true
                    Task {
                        do { try await Task.detached(priority: .utility) { try StartupService.toggle(entry) }.value; message = entry.disabled ? "已恢复启动项。" : "已停用；可在本页恢复。" }
                        catch { message = error.localizedDescription }
                        pending = nil; loading = false; refresh()
                    }
                }
            }
            Button("取消", role: .cancel) { pending = nil }
        } message: { Text("可能影响该软件的同步、代理、更新或后台功能。文件会在用户 LaunchAgents 与Cherry blossom停用目录之间移动。") }
        .alert("启动项管理", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("知道了") { message = nil }
        } message: { Text(message ?? "") }
    }
    private func refresh() {
        guard !loading else { return }; loading = true
        Task { entries = await Task.detached(priority: .utility) { StartupService.entries() }.value; loading = false }
    }
}
