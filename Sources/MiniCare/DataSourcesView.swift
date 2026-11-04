import SwiftUI
import MiniCareCore
import MiniCareUI

struct DataSourcesView: View {
    @Environment(\.dismiss) private var dismiss
    let snapshot: MachineSnapshot
    private let rows: [(String, String, String)] = [
        ("CPU 总忙碌率", "Mach host_statistics / HOST_CPU_LOAD_INFO", "两次内核 CPU tick 差值；全机归一化 0–100%。首次不显示速率。"),
        ("每核心 CPU", "Mach host_processor_info", "逐核心 tick 差值，核心编号为内核原始顺序，不推测 P/E 核映射。"),
        ("GPU 忙碌率", "IOKit IOAccelerator / PerformanceStatistics", "驱动提供的 Device Utilization %；没有数据就显示不可用，不推测频率或功耗。"),
        ("内存分类", "Mach host_statistics64 / HOST_VM_INFO64", "应用=(internal−purgeable)页，有线=wire_count，压缩=compressor_page_count；均乘内核页大小。"),
        ("内存压力 / 交换", "sysctl kern.memorystatus_vm_pressure_level / vm.swapusage", "保留系统压力等级；不是用使用率猜测压力。内存使用二进制容量显示。"),
        ("应用内存 / CPU", "libproc proc_pid_rusage v2", "物理 footprint；CPU 时间按 mach_timebase 换算。按应用包合并，系统拒绝的进程明确计数。"),
        ("网速", "sysctl NET_RT_IFLIST2 / if_msghdr2", "64 位字节计数差值除实际单调时钟间隔。合计启用的 en 接口，避免 VPN 重复计数。"),
        ("风扇 / CPU 热区", "AppleSMC 只读键", "F0Ac/Mn/Mx/Tg/Md；CPU 热区原始键值另列。硬件接口未公开完整语义，缺失值不补零。"),
        ("磁盘容量 / I/O", "statfs / diskutil / IOKit IOBlockStorageDriver", "容量约 30 秒更新；拓扑缓存并响应挂载变化。读写为物理盘计数差值，APFS 卷共享物理盘。")
    ]
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack { Text("数据来源与采样口径").font(.title2.weight(.semibold)); Spacer(); Button("完成") { dismiss() }.keyboardShortcut(.cancelAction) }
            HStack {
                Label("采样时间", systemImage: "clock")
                Text(snapshot.updated.formatted(date: .omitted, time: .standard)).monospacedDigit()
                Spacer()
                Text("距当前 \(max(0, Int(Date().timeIntervalSince(snapshot.updated)))) 秒").foregroundStyle(.secondary)
            }.font(.caption)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(rows, id: \.0) { title, source, detail in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(title).font(.headline)
                            Text(source).font(.caption.monospaced()).foregroundStyle(CareTheme.accent).textSelection(.enabled)
                            Text(detail).font(.callout).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Divider()
                    }
                }
            }
            Text("核心明细与GPU读数最多每5秒更新，磁盘容量约每30秒更新。所有数据来自本机内核、驱动或硬件读数。权限不能消除采样时差、硬件传感器误差或接口语义限制；这里提供可追溯来源，而不声称仪器级的绝对准确。")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(24).frame(width: 730, height: 640).background(CareTheme.surface)
    }
}
