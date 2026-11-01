import SwiftUI
import AppKit
import CherryToolsCore
import MiniCareUI

struct FinderToolsPage: View {
    @State private var configuration = FinderToolsConfiguration.load()
    @State private var message: String?
    @State private var importing = false
    @State private var pendingImport = false
    var body: some View {
        PageHeading(title: "访达工具", subtitle: "精简右键菜单，按当前文件显示适用操作。")
        Card {
            HStack {
                Toggle("启用 Cherry blossom 访达菜单", isOn: $configuration.enabled)
                Spacer()
                Button("导入 RClick 设置…") { pendingImport = true }.disabled(importing)
                Button("管理访达扩展") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.ExtensionsPreferences")!) }
            }
            Text("空白处直接新建文件；选中文件后，常用操作统一收在 Cherry blossom 子菜单。Keka 等其他扩展的入口由系统单独管理。") .font(.caption).foregroundStyle(.secondary)
            if importing { ProgressView().controlSize(.small) }
        }
        Card(title: "新建文件类型") {
            ForEach(configuration.fileTypes.indices, id: \.self) { index in
                HStack {
                    Text(configuration.fileTypes[index].name).font(.headline).frame(width: 90, alignment: .leading)
                    Text(configuration.fileTypes[index].fileExtension).font(.caption).foregroundStyle(.secondary).frame(width: 65)
                    Text(templateDescription(configuration.fileTypes[index])).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    if let path = configuration.fileTypes[index].openAppPath, !path.isEmpty, !FileManager.default.fileExists(atPath: path) { Text("打开应用已失效").font(.caption).foregroundStyle(.orange) }
                    Spacer()
                    Button("选择模板…") { chooseTemplate(index) }
                    Button("打开方式…") { chooseApplication(index) }
                }.padding(.vertical, 5)
                Divider()
            }
            Text("文档类型使用真实模板；TXT、Markdown 与 JSON 可直接创建。新建文件使用排他创建，遇到同名文件不会覆盖。") .font(.caption).foregroundStyle(.secondary)
        }
        Card(title: "打开方式") {
            ForEach(configuration.applications) { application in
                HStack { Text(application.name).font(.headline); Text((FileManager.default.fileExists(atPath: application.path) ? "可用 · " : "位置失效 · ") + application.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle); Spacer() }
            }
        }
        Card(title: "常用文件夹与文件操作") {
            ForEach(configuration.directories) { directory in HStack { Text(directory.name); Spacer(); Text((FileManager.default.fileExists(atPath: directory.path) ? "可用 · " : "目录离线或失效 · ") + directory.path).font(.caption).foregroundStyle(.secondary) } }
            Divider()
            Text("已启用：" + configuration.actions.map { ["copy-path": "复制路径", "delete-direct": "确认后永久删除", "hide": "隐藏", "unhide": "取消隐藏"][$0] ?? $0 }.joined(separator: "、")).font(.callout)
            Text("菜单按打开、归档、目录和危险操作分组；仅归档文件显示解压。永久删除放在末尾，始终列出具体项目并要求确认。") .font(.caption).foregroundStyle(.secondary)
            Toggle("添加原生压缩与解压入口", isOn: Binding(get: { configuration.actions.contains("archive-compress") }, set: { enabled in
                configuration.actions.removeAll { $0 == "archive-compress" || $0 == "archive-extract" }
                if enabled { configuration.actions += ["archive-compress", "archive-extract"] }
                save()
            }))
        }
        .onChange(of: configuration.enabled) { _, _ in save() }
        .confirmationDialog("导入现有 RClick 的菜单和设置？", isPresented: $pendingImport, titleVisibility: .visible) {
            Button("导入，保留原软件和设置") { importing = true; Task { do { let data = try await Task.detached(priority: .utility) { try FinderToolsImporter.importRClick() }.value; configuration = data; save(); message = "菜单已导入。启用并验证后，再决定是否卸载 RClick。" } catch { message = error.localizedDescription }; importing = false } }
            Button("取消", role: .cancel) {}
        }
        .alert("访达工具", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) { Button("知道了") { message = nil } } message: { Text(message ?? "") }
    }
    private func templateDescription(_ type: FinderFileType) -> String {
        if let template = type.templatePath, !template.isEmpty { return (FileManager.default.isReadableFile(atPath: template) ? "模板可读 · " : "模板不可读或已失效 · ") + template }
        let ext = type.fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if ["txt", "md", "json"].contains(ext) { return "内建文本格式" }
        if Bundle.main.resourceURL.map({ FileManager.default.fileExists(atPath: $0.appendingPathComponent("Templates/Blank." + ext).path) }) == true { return "内建有效空白文档" }
        return "需要选择有效模板后使用"
    }
    private func chooseTemplate(_ index: Int) {
        let panel = NSOpenPanel(); panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.prompt = "使用这个模板"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        configuration.fileTypes[index].templatePath = url.path; save()
    }
    private func chooseApplication(_ index: Int) {
        let panel = NSOpenPanel(); panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowedContentTypes = [.application]; panel.prompt = "使用这个应用打开"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        configuration.fileTypes[index].openAppPath = url.path; save()
    }
    private func save() {
        do { try configuration.save(); DistributedNotificationCenter.default().postNotificationName(Notification.Name("local.sean.MiniCare.finderChanged"), object: nil, userInfo: nil, deliverImmediately: true) }
        catch { message = error.localizedDescription }
    }
}
