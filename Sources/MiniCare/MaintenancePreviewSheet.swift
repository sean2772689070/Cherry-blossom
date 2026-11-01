import SwiftUI
import AppKit
import MiniCareCore
import MiniCareUI

struct MaintenancePreviewSheet: View {
    @Bindable var model: AppMaintenanceModel
    let plan: MaintenancePlan
    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<String>()
    var allowed: Set<String> { Set(plan.entries.filter { $0.blocked == nil }.map(\.id)) }
    var bytes: Int64 { plan.entries.filter { selected.contains($0.id) }.reduce(0) { $0 + $1.bytes } }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(plan.title).font(.system(size: 22, weight: .semibold))
            Text(plan.app == nil ? "核对所选项目后移到废纸篓，可在操作记录中恢复。" : "默认勾选该软件独占的数据，包括设置、应用支持文件与容器；其中可能含账号、聊天记录或工作数据。请核对后确认。")
                .font(.callout).foregroundStyle(.secondary)
            if plan.entries.contains(where: { $0.kind == .container || $0.kind == .group }) || !plan.issues.isEmpty {
                HStack(alignment: .top, spacing: 12) {
                    Text("macOS 可能要求其他应用数据访问权限。若容器无法处理，请为 Cherry blossom 开启完全磁盘访问权限后重新预览。").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("权限设置") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!) }
                    Button("显示本软件") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                }
            }
            HStack {
                Text("\(selected.count) 项 · \(Format.bytes(bytes))").font(.headline)
                Spacer()
                Button("选择可处理项目") { selected = allowed }.disabled(model.busy)
                Button("清除选择") { selected = [] }.disabled(model.busy)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(plan.entries) { entry in
                        HStack(alignment: .top, spacing: 12) {
                            Toggle("选择 \(entry.name)", isOn: Binding(get: { selected.contains(entry.id) }, set: { if $0 { selected.insert(entry.id) } else { selected.remove(entry.id) } }))
                                .labelsHidden().toggleStyle(.checkbox).disabled(entry.blocked != nil || model.busy)
                            VStack(alignment: .leading, spacing: 5) {
                                HStack { Text(entry.name).font(.headline); Text(entry.kind.rawValue).font(.caption).foregroundStyle(.secondary) }
                                Text(entry.url.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                Text(entry.evidence).font(.caption).foregroundStyle(.secondary)
                                if let reason = entry.blocked { Label("保留 · " + reason, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer(minLength: 0)
                            Text(Format.bytes(entry.bytes)).font(.callout).monospacedDigit()
                        }
                        Divider()
                    }
                    if !plan.issues.isEmpty {
                        Text("需要留意").font(.headline)
                        ForEach(plan.issues) { issue in
                            HStack(alignment: .top) { VStack(alignment: .leading, spacing: 4) { Text(issue.message).font(.callout); Text(issue.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }; Spacer(); Button("在访达查看") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: issue.path)]) } }
                        }
                    }
                }.padding(3)
            }.frame(minHeight: 180, maxHeight: 390)
            Text("先停止可处理的用户启动代理，再移动关联文件，最后处理应用。任何失败或保留项都会写入记录；系统扩展及权限助手须完成原厂流程后复查。")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            HStack {
                if model.busy { ProgressView().controlSize(.small); Text("正在处理并复查…").font(.callout) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.busy)
                Button("确认移到废纸篓", role: .destructive) { Task { await model.execute(plan, selected: selected) } }
                    .buttonStyle(.borderedProminent).tint(CareTheme.accent).disabled(model.busy || selected.isEmpty)
            }
        }.padding(26).frame(width: 740)
        .onAppear { selected = Set(plan.entries.filter { $0.defaultSelected && $0.blocked == nil }.map(\.id)) }
        .interactiveDismissDisabled(model.busy)
    }
}
