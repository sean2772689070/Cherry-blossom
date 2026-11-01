import SwiftUI
import AppKit
import MiniCareCore
import MiniCareUI

struct MaintenanceOutcomeView: View {
    let receipt: RemovalReceipt
    var body: some View {
        Card(title: receipt.interrupted ? "发现未完成的操作" : "本次处理结果") {
            if let bytes = receipt.estimatedBytes { LabeledContent("扫描时估算", value: Format.bytes(bytes)) }
            LabeledContent("已移入废纸篓", value: "\(receipt.movedCount) 项 · 已恢复 \(receipt.restoredCount) 项")
            LabeledContent("未完成", value: "\(receipt.failures.count) 项")
            Text("移入废纸篓后尚未确认释放空间；清空废纸篓后才会释放相应空间。APFS 共享块和快照也会影响实际变化。")
                .font(.caption).foregroundStyle(.secondary)
            if receipt.interrupted {
                Text("该操作尚未记录完成。若原任务仍在运行，请先等待；中断后请核对已移动项目，再重新扫描剩余项。不会自动继续删除。")
                if let path = receipt.pendingPath {
                    Text("中断时正在处理：\(path)。若原位置已不存在，请在访达废纸篓中核对。").font(.caption).textSelection(.enabled)
                    Button("查看中断项目的原目录") { NSWorkspace.shared.open(URL(fileURLWithPath: path).deletingLastPathComponent()) }
                }
            }
            ForEach(Array(receipt.failures.prefix(10).enumerated()), id: \.offset) { _, failure in
                Text(failure).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            HStack {
                Button("打开废纸篓") { NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".Trash")) }
                Button("操作记录与恢复") {
                    DistributedNotificationCenter.default().postNotificationName(Notification.Name("local.sean.MiniCare.showPage"), object: "apps-history", userInfo: nil, deliverImmediately: true)
                }
            }
        }
    }
}
