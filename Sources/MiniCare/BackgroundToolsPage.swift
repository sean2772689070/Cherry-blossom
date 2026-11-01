import SwiftUI
import CherryToolsCore
import MiniCareUI

struct BackgroundToolsPage: View {
    let kind: String
    @State private var restoreConfirm = false
    @State private var message: String?
    var body: some View {
        PageHeading(title: "压缩与解压", subtitle: "独立后台队列处理文件，关闭主界面不会中断任务。")
        Card {
            Text("Finder 中一键压缩，双击归档直接解压。密码与压缩选项按需显示，结果保存在当前目录，重名自动编号。")
            Button("打开归档任务与选项") { ToolsBackgroundClient.show("archives") }
                .buttonStyle(.borderedProminent)
            Button("恢复接管前的默认打开方式…") { restoreConfirm = true }
        }
        .confirmationDialog("恢复归档默认打开方式？", isPresented: $restoreConfirm) {
            Button("恢复可用的原应用") {
                do { message = "已恢复 \(try ArchiveAssociations.restorePrevious()) 项默认打开方式。" }
                catch { message = error.localizedDescription }
            }
        } message: { Text("仅恢复仍由 Cherry blossom 管理且原应用存在的关联；已自行更改的关联会保留。") }
        .alert("文件关联", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) { Button("知道了") { message = nil } } message: { Text(message ?? "") }
    }
}
