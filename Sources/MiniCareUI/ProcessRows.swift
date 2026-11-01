import SwiftUI
import MiniCareCore
import AppKit

public struct ProcessRows: View {
    let snapshot: ProcessSnapshot?
    let limit: Int
    let compact: Bool
    let onTerminate: ((ProcessGroup) -> Void)?
    public init(snapshot: ProcessSnapshot?, limit: Int = 6, compact: Bool = false, onTerminate: ((ProcessGroup) -> Void)? = nil) { self.snapshot = snapshot; self.limit = limit; self.compact = compact; self.onTerminate = onTerminate }
    public var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 12) {
            if let snapshot {
                let maximum = max(1, snapshot.groups.first?.footprint ?? 1)
                let quittable = compact && onTerminate != nil ? ApplicationActions.quittablePaths : []
                ForEach(Array(snapshot.groups.prefix(limit))) { group in
                    HStack(spacing: 10) {
                        ProcessIcon(path: group.path, size: compact ? 26 : 32).saturation(0)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(group.name).font(.system(size: compact ? 12 : 13, weight: .medium)).lineLimit(1)
                                Spacer()
                                Text(Format.memory(group.footprint)).font(.system(size: compact ? 12 : 13, weight: .medium)).monospacedDigit()
                                if compact, group.canTerminate, quittable.contains(URL(fileURLWithPath: group.path).resolvingSymlinksInPath().path), let onTerminate {
                                    Button { onTerminate(group) } label: { Image(systemName: "power") }
                                        .buttonStyle(.borderless).help("退出软件并释放其内存")
                                }
                            }
                            if !compact {
                                GeometryReader { geometry in
                                    Capsule().fill(CareTheme.inset)
                                    Capsule().fill(CareTheme.accent.opacity(0.4)).frame(width: geometry.size.width * min(1, Double(group.footprint) / Double(maximum)))
                                }.frame(height: 3)
                            }
                            if !compact {
                                Text("\(group.count) 个进程 · CPU \(group.cpu.map { String(format: "%.1f%%", $0) } ?? "采样中")")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }.padding(.vertical, compact ? 4 : 0).accessibilityElement(children: .contain)
                    if compact { Divider() }
                }
                if snapshot.truncated { Text("进程数量达到采样上限，排行不完整").font(.caption).foregroundStyle(.secondary) }
                Text("物理内存 footprint · 按应用合计\(snapshot.unreadable > 0 ? " · \(snapshot.unreadable) 个进程受系统限制" : "")")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else { ProgressView("正在读取进程…").controlSize(.small).frame(maxWidth: .infinity, minHeight: 90) }
        }
    }
}

private struct ProcessIcon: View {
    let path: String
    let size: CGFloat
    @State private var image: NSImage?
    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().interpolation(.high) }
            else { Image(systemName: "app.fill").foregroundStyle(CareTheme.accent) }
        }.frame(width: size, height: size)
        .task(id: path) {
            if path.hasPrefix("/") { image = NSWorkspace.shared.icon(forFile: path) }
        }
        .accessibilityHidden(true)
    }
}
