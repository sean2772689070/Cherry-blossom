import SwiftUI
import AppKit
import ImageIO
import MiniCareCore
import MiniCareUI

/// Decoded images have a strict count and pixel-cost budget; feature extraction uses a separate cache.
actor PhotoPreviewCache {
    static let shared = PhotoPreviewCache()
    private struct Entry { let image: CGImage; let cost: Int; var used: UInt64 }
    private var entries: [String: Entry] = [:]
    private var serial: UInt64 = 0
    private var cost = 0
    private var decodes = 0
    func image(_ file: AnalysisFile, maxSize: Int) async -> CGImage? {
        guard FileIdentity(file.url) == file.identity else { return nil }
        let key = "\(file.id)|\(file.identity.device)|\(file.identity.inode)|\(file.identity.modifiedSeconds)|\(file.identity.modifiedNanos)|\(file.identity.changedSeconds ?? 0)|\(file.identity.changedNanos ?? 0)|\(maxSize)"
        serial &+= 1
        if var entry = entries[key] { entry.used = serial; entries[key] = entry; return entry.image }
        while decodes >= 2 {
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return nil }
        }
        guard !Task.isCancelled else { return nil }
        if var entry = entries[key] { serial &+= 1; entry.used = serial; entries[key] = entry; return entry.image }
        decodes += 1
        defer { decodes -= 1 }
        let worker = Task.detached(priority: .utility) { () -> CGImage? in
            guard !Task.isCancelled, FileIdentity(file.url) == file.identity else { return nil }
            let image = autoreleasepool { PhotoAnalysis.thumbnail(file.url, maxSize: maxSize) }
            guard FileIdentity(file.url) == file.identity else { return nil }
            return image
        }
        let image = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        guard let image, !Task.isCancelled else { return nil }
        let bytes = image.bytesPerRow * image.height
        guard bytes <= 24 * 1024 * 1024 else { return image }
        while entries.count >= 64 || cost + bytes > 24 * 1024 * 1024 {
            guard let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key, let old = entries.removeValue(forKey: oldest) else { break }
            cost -= old.cost
        }
        if let old = entries.removeValue(forKey: key) { cost -= old.cost }
        entries[key] = Entry(image: image, cost: bytes, used: serial); cost += bytes
        return image
    }
}

struct PhotoComparisonSheet: View {
    let group: FileGroup
    @Environment(\.dismiss) private var dismiss
    @State private var left = 0
    @State private var right = 1
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack { Text("并排核对照片").font(.title2.bold()); Spacer(); Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction) }
            Text(group.evidence).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 20) { column($left); column($right) }
            Text("分辨率、体积和日期用于人工对照，不代表画质或应当保留的照片。这里只做预览，选择仍在原列表中完成。")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(24).frame(minWidth: 820, minHeight: 560)
    }
    private func column(_ index: Binding<Int>) -> some View {
        let file = group.files[index.wrappedValue]
        return VStack(alignment: .leading, spacing: 10) {
            Picker("对照照片", selection: index) { ForEach(group.files.indices, id: \.self) { i in Text(group.files[i].name).tag(i) } }
            PhotoComparisonImage(file: file).frame(maxWidth: .infinity).frame(height: 350)
            Text(file.url.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
            Text("\(Format.bytes(file.identity.bytes)) · 修改于 \(file.modified.formatted())").font(.caption)
            revealButton(file.url)
        }.frame(maxWidth: .infinity)
    }
}
private struct PhotoComparisonImage: View {
    let file: AnalysisFile
    @State private var image: NSImage?
    @State private var dimensions = ""
    @State private var loading = true
    var body: some View {
        VStack {
            if let image { Image(nsImage: image).resizable().scaledToFit() }
            else if loading { ProgressView() }
            else { Label("照片无法读取或已变化", systemImage: "photo.badge.exclamationmark") }
            Text(dimensions).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(CareTheme.inset)
        .task(id: file.id) {
            image = nil; dimensions = ""; loading = true
            let cg = await PhotoPreviewCache.shared.image(file, maxSize: 1200)
            guard !Task.isCancelled else { return }
            image = cg.map { NSImage(cgImage: $0, size: .zero) }
            dimensions = await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithURL(file.url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                      let values = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
                      let width = values[kCGImagePropertyPixelWidth as String] as? Int, let height = values[kCGImagePropertyPixelHeight as String] as? Int else { return "原始尺寸不可用" }
                return "原始尺寸 \(width) × \(height)"
            }.value
            loading = false
        }
    }
}
