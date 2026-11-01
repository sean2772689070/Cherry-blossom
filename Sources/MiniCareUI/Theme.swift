import SwiftUI
import AppKit
import MiniCareCore

/// A cherry-blossom palette shared by both on-demand frontends. The monitor never
/// links this module, so SwiftUI, image decoding and charts stay out of its loop.
public enum CareTheme {
    public static let accent = Color(nsColor: adaptive(light: 0xA23B64, dark: 0xF0A6BF))
    public static let secondarySeries = Color(nsColor: adaptive(light: 0xAD728A, dark: 0xBB7C94))
    public static let tertiarySeries = Color(nsColor: adaptive(light: 0xD8A6B9, dark: 0x88546A))
    public static let canvas = Color(nsColor: adaptive(light: 0xFFFCFD, dark: 0x20191D))
    public static let surface = Color(nsColor: adaptive(light: 0xFBF1F5, dark: 0x2D2228))
    public static let inset = Color(nsColor: adaptive(light: 0xF3DFE8, dark: 0x432D38))
    public static let sidebar = Color(nsColor: adaptive(light: 0xF8EDF2, dark: 0x291E24))
    public static let inverse = Color(nsColor: adaptive(light: 0xFFFFFF, dark: 0x29151F))
    public static let line = Color(nsColor: .separatorColor).opacity(0.65)
    public static let radius: CGFloat = 12
    private static func adaptive(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let color = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: Double((color >> 16) & 255) / 255, green: Double((color >> 8) & 255) / 255, blue: Double(color & 255) / 255, alpha: 1)
        }
    }
}

public struct CareSymbol: View {
    let name: String
    let size: CGFloat
    public init(_ name: String, size: CGFloat = 17) { self.name = name; self.size = size }
    public var body: some View {
        Image(systemName: name).font(.system(size: size, weight: .regular))
            .symbolRenderingMode(.monochrome).foregroundStyle(CareTheme.accent)
            .frame(width: size + 8, height: size + 8).accessibilityHidden(true)
    }
}

public struct CareBrand: View {
    let size: CGFloat
    public init(size: CGFloat = 40) { self.size = size }
    public var body: some View {
        Group {
            if let image = CareBrandAsset.image {
                Image(nsImage: image).resizable().interpolation(.high)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: size * 0.22).fill(CareTheme.inset)
                    Image(systemName: "camera.macro").resizable().scaledToFit().padding(size * 0.20).foregroundStyle(CareTheme.accent)
                }.padding(size * 0.07)
            }
        }.frame(width: size, height: size).accessibilityLabel("Cherry blossom图标")
    }
}

@MainActor public enum CareBrandAsset {
    public static let image: NSImage? = {
        // All three app bundles own their resource. Parent lookup also supports
        // a nested frontend opened directly while developing or recovering.
        var bundleURL = Bundle.main.bundleURL
        for _ in 0..<5 {
            let resources = bundleURL.appendingPathComponent("Contents/Resources")
            for name in ["CherryBlossom.icns", "AppIcon-preview.png"] {
                if let image = NSImage(contentsOf: resources.appendingPathComponent(name)), image.isValid {
                    image.isTemplate = false
                    return image
                }
            }
            bundleURL.deleteLastPathComponent()
        }
        return nil
    }()
    public static func installApplicationIcon() {
        if let image { NSApplication.shared.applicationIconImage = image }
    }
}

public struct CarePrimaryButtonStyle: ButtonStyle {
    public init() {}
    @Environment(\.isEnabled) private var enabled
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .semibold))
            .foregroundStyle(CareTheme.inverse).frame(maxWidth: .infinity, minHeight: 36)
            .background(CareTheme.accent.opacity(enabled ? configuration.isPressed ? 0.75 : 1 : 0.35), in: RoundedRectangle(cornerRadius: 9))
    }
}

public struct CareMemoryComposition: View {
    let memory: MemoryBreakdown?
    let total: UInt64
    public init(memory: MemoryBreakdown?, total: UInt64) { self.memory = memory; self.total = total }
    public var body: some View {
        if let memory, memory.valid, total > 0 {
            VStack(alignment: .leading, spacing: 8) {
                GeometryReader { geometry in
                    HStack(spacing: 1) {
                        part(memory.app, color: CareTheme.accent, width: geometry.size.width)
                        part(memory.wired, color: CareTheme.secondarySeries, width: geometry.size.width)
                        part(memory.compressed, color: CareTheme.tertiarySeries, width: geometry.size.width)
                        part(memory.cached, color: CareTheme.inset, width: geometry.size.width)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 7).background(CareTheme.inset.opacity(0.35)).clipShape(RoundedRectangle(cornerRadius: 3))
                HStack(spacing: 14) {
                    key("应用", CareTheme.accent); key("有线", CareTheme.secondarySeries)
                    key("压缩", CareTheme.tertiarySeries); key("缓存", CareTheme.inset)
                }.font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("内存组成")
            .accessibilityValue("应用 \(Format.memory(memory.app))，有线 \(Format.memory(memory.wired))，压缩 \(Format.memory(memory.compressed))，缓存 \(Format.memory(memory.cached))")
        }
    }
    private func part(_ bytes: UInt64, color: Color, width: CGFloat) -> some View {
        color.frame(width: max(0, (width - 3) * min(1, Double(bytes) / Double(total))))
    }
    private func key(_ text: String, _ color: Color) -> some View {
        HStack(spacing: 4) { RoundedRectangle(cornerRadius: 1).fill(color).frame(width: 5, height: 5); Text(text) }
    }
}

public struct CareSurface<Content: View>: View {
    private let content: Content
    private let padding: CGFloat
    public init(padding: CGFloat = 18, @ViewBuilder content: () -> Content) { self.content = content(); self.padding = padding }
    public var body: some View {
        VStack(alignment: .leading, spacing: 16) { content }
            .padding(padding).frame(maxWidth: .infinity, alignment: .leading)
            .background(CareTheme.surface, in: RoundedRectangle(cornerRadius: CareTheme.radius))
    }
}
