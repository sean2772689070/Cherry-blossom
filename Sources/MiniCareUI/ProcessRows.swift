import SwiftUI
import MiniCareCore
import AppKit

public struct ProcessRows: View {
    let snapshot: ProcessSnapshot?
    let limit: Int
    let compact: Bool
    let unavailableMessage: String?
    let onTerminate: ((ProcessGroup) -> Void)?
    public init(snapshot: ProcessSnapshot?, limit: Int = 6, compact: Bool = false, unavailableMessage: String? = nil, onTerminate: ((ProcessGroup) -> Void)? = nil) {
        self.snapshot = snapshot; self.limit = limit; self.compact = compact
        self.unavailableMessage = unavailableMessage; self.onTerminate = onTerminate
    }
    public var body: some View {
        LazyVStack(alignment: .leading, spacing: compact ? 8 : 12) {
            if let snapshot {
                let applications = snapshot.applications
                let maximum = max(1, applications.first?.footprint ?? 1)
                let quittable = compact && onTerminate != nil ? ApplicationActions.quittableProcessIDs : []
                ForEach(applications.prefix(limit)) { group in
                    HStack(spacing: 10) {
                        ProcessIcon(path: group.path, size: compact ? 26 : 32)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(group.name).font(.system(size: compact ? 12 : 13, weight: .medium)).lineLimit(1)
                                Spacer()
                                Text(Format.memory(group.footprint)).font(.system(size: compact ? 12 : 13, weight: .medium)).monospacedDigit()
                                if compact, group.canTerminate, group.pids.contains(where: quittable.contains), let onTerminate {
                                    Button { onTerminate(group) } label: { Image(systemName: "power") }
                                        .buttonStyle(.borderless).help("退出 \(group.name)")
                                        .accessibilityLabel("退出 \(group.name)")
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
                if applications.isEmpty { Text("当前没有可显示的软件").font(.callout).foregroundStyle(.secondary) }
                if snapshot.truncated { Text("进程数量达到采样上限，排行不完整").font(.caption).foregroundStyle(.secondary) }
                Text("物理内存 footprint · 按应用合计\(snapshot.unreadable > 0 ? " · \(snapshot.unreadable) 个进程受系统限制" : "")")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if let unavailableMessage {
                Label(unavailableMessage, systemImage: "pause.circle")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 90)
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
            image = path.hasPrefix("/") ? ProcessIconCache.shared.image(for: path) : nil
        }
        .accessibilityHidden(true)
    }
}

/// Keep only the small representation used in the list. Workspace icons can
/// contain large source images; a bounded cache also avoids decoding again when
/// a lazy row scrolls back into view.
@MainActor private final class ProcessIconCache {
    static let shared = ProcessIconCache()
    private let images = NSCache<NSString, NSImage>()
    private init() {
        images.countLimit = 64
        images.totalCostLimit = 2 * 1024 * 1024
    }
    func image(for path: String) -> NSImage {
        let key = path as NSString
        if let cached = images.object(forKey: key) { return cached }
        let source = NSWorkspace.shared.icon(forFile: path)
        guard let pixels = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: pixels) else { return source }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        source.draw(in: NSRect(x: 0, y: 0, width: 64, height: 64), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        pixels.size = NSSize(width: 32, height: 32)
        let image = NSImage(size: pixels.size)
        image.addRepresentation(pixels)
        images.setObject(image, forKey: key, cost: pixels.bytesPerRow * pixels.pixelsHigh)
        return image
    }
}
