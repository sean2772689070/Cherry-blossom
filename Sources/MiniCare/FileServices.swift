import MiniCareCore
import Foundation
import AppKit
import CNativeSensors

struct ApplicationInventory: Sendable {
    var apps: [InstalledApp] = []
    var issues: [MaintenanceIssue] = []
    var cancelled = false
    func requireComplete() throws {
        guard !cancelled, issues.isEmpty else {
            throw AnalysisError("应用清单不完整，无法确认数据是否共享。请连接搜索位置并解决读取权限后重新扫描。")
        }
    }
}

enum FileServices {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let cacheRules: [(String, String, String)] = [
        ("Xcode 构建缓存", "下次编译时会重新生成；请先退出 Xcode。", "Library/Developer/Xcode/DerivedData"),
        ("Homebrew 下载缓存", "清理后，安装软件时可能需要重新下载。", "Library/Caches/Homebrew"),
        ("npm 下载缓存", "保留项目和 node_modules；需要时重新下载依赖。", ".npm/_cacache"),
        ("Python pip 缓存", "保留虚拟环境；需要时重新下载安装包。", "Library/Caches/pip"),
        ("uv 下载缓存", "需要时重新下载 Python 安装包。", ".cache/uv"),
        ("Go 编译缓存", "下次构建会重新编译。", "Library/Caches/go-build"),
        ("Swift Package 缓存", "下次解析依赖时可能需要重新下载。", "Library/Caches/org.swift.swiftpm")
    ]

    static func isPlainDirectory(_ url: URL) -> Bool {
        guard let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return v.isDirectory == true && v.isSymbolicLink != true
    }

    static func scan(_ requestedRoot: URL, includeDetails: Bool = true, progress: ScanProgress? = nil) -> SpaceResult {
        var result = SpaceResult()
        guard isPlainDirectory(requestedRoot) else { result.skipped = 1; result.issues = ["扫描目录不可访问或已变为链接"]; return result }
        let root = requestedRoot.resolvingSymlinksInPath().standardizedFileURL
        let accumulator = SpaceScanAccumulator(includeDetails: includeDetails, progress: progress)
        let status = root.path.withCString { path in
            mc_walk_files(path, { entry, context in
                guard let entry, let context else { return false }
                return Unmanaged<SpaceScanAccumulator>.fromOpaque(context).takeUnretainedValue().accept(entry.pointee)
            }, Unmanaged.passUnretained(accumulator).toOpaque())
        }
        return accumulator.finish(status: status)
    }

    static func cleanupItems() -> [CleanupItem] {
        var items: [CleanupItem] = []
        for rule in cacheRules {
            if Task.isCancelled { break }
            let source = home.appendingPathComponent(rule.2)
            guard let url = cacheLocation(rule.2), isPlainDirectory(url) else { continue }
            let result = scan(url, includeDetails: false)
            if result.total > 0 || result.skipped > 0 {
                let migrated = source.standardizedFileURL != url
                items.append(CleanupItem(name: rule.0, detail: rule.1 + (migrated ? " 已迁移至外接盘，清理时保留迁移链接。" : ""), url: url, size: result.total, skipped: result.skipped))
            }
        }
        return items.sorted { $0.size > $1.size }
    }

    static func cacheLocation(_ relativePath: String) -> URL? {
        let source = home.appendingPathComponent(relativePath).standardizedFileURL
        let resolved = source.resolvingSymlinksInPath().standardizedFileURL
        // Explicitly allow only the storage migration configured on this Mac.
        // Never treat an arbitrary symlink target as a removable cache root.
        let migrated = LocalPaths.current.migrationURL(for: relativePath)
        guard resolved == source || resolved == migrated else { return nil }
        return resolved
    }

    static func trashCacheContents(_ url: URL, move: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) throws {
        guard permittedCacheRemoval(url), isPlainDirectory(url) else {
            throw NSError(domain: "MiniCare", code: 1, userInfo: [NSLocalizedDescriptionKey: "缓存位置已变化，请重新扫描。"])
        }
        let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
        var failures: [String] = []
        for child in children {
            // Keep both the actual cache root and any migration symlink in place.
            guard permittedCacheRemoval(url), isPlainDirectory(url), child.deletingLastPathComponent().standardizedFileURL.path == url.standardizedFileURL.path else {
                throw NSError(domain: "MiniCare", code: 2, userInfo: [NSLocalizedDescriptionKey: "缓存路径在清理时发生变化。"])
            }
            do { try move(child) }
            catch { failures.append("\(child.lastPathComponent)：\(error.localizedDescription)") }
        }
        if !failures.isEmpty {
            throw NSError(domain: "MiniCare", code: 3, userInfo: [NSLocalizedDescriptionKey: failures.joined(separator: "\n")])
        }
    }

    static func applicationRoots() -> [URL] {
        var roots = [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")]
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsLocalKey, .volumeIsBrowsableKey], options: [.skipHiddenVolumes]) ?? []
        for volume in volumes where volume.path.hasPrefix("/Volumes/") {
            let values = try? volume.resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsBrowsableKey])
            guard values?.volumeIsLocal == true, values?.volumeIsBrowsable != false else { continue }
            roots.append(volume)
            let applications = volume.appendingPathComponent("Applications")
            if isPlainDirectory(applications) { roots.append(applications) }
        }
        roots += (UserDefaults.standard.stringArray(forKey: "applicationSearchFolders") ?? []).map { URL(fileURLWithPath: $0) }.filter { isPlainDirectory($0) }
        var seen = Set<String>()
        return roots.map { $0.resolvingSymlinksInPath().standardizedFileURL }.filter { seen.insert($0.path).inserted }
    }

    static func isDiscoverableApplication(_ requested: URL) -> Bool {
        let url = requested.standardizedFileURL
        guard url.pathExtension.lowercased() == "app", url.path == url.resolvingSymlinksInPath().standardizedFileURL.path,
              !url.path.hasPrefix("/System/"), !url.path.contains("/.Trash/"), !url.path.contains("/.Trashes/") else { return false }
        return applicationRoots().contains { root in
            guard url.path.hasPrefix(root.path + "/") else { return false }
            let depth = url.pathComponents.count - root.pathComponents.count
            return depth <= (root.deletingLastPathComponent().path == "/Volumes" ? 1 : 3)
        }
    }

    static func applications() -> [InstalledApp] { discoverApplications().apps }

    static func discoverApplications() -> ApplicationInventory {
        var result = ApplicationInventory()
        var apps: [InstalledApp] = []
        var seen = Set<String>()
        for root in applicationRoots() {
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles], errorHandler: { url, _ in
                if result.issues.count < 40 { result.issues.append(MaintenanceIssue(path: url.path, message: "此应用搜索位置无法读取，清单可能不完整。")) }
                return true
            }) else {
                if UninstallDiscovery.exists(root) { result.issues.append(MaintenanceIssue(path: root.path, message: "应用搜索位置无法访问。")) }
                continue
            }
            for case let rawURL as URL in walker {
                if Task.isCancelled { result.cancelled = true; break }
                let relativeDepth = rawURL.pathComponents.count - root.pathComponents.count
                if rawURL.pathExtension.lowercased() == "app" {
                    if isPlainDirectory(rawURL) { walker.skipDescendants() }
                    let url = rawURL.resolvingSymlinksInPath().standardizedFileURL
                    guard seen.insert(url.path).inserted, let bundle = Bundle(url: url),
                          let identifier = bundle.bundleIdentifier,
                          identifier != Bundle.main.bundleIdentifier else { continue }
                    apps.append(InstalledApp(name: bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? url.deletingPathExtension().lastPathComponent, bundleID: identifier, version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—", url: url))
                } else if isPlainDirectory(rawURL) {
                    // Mounted roots are deliberately shallow: never walk the work
                    // disk's code, backups or migrated application data to find apps.
                    let volumeRoot = root.deletingLastPathComponent().path == "/Volumes"
                    if relativeDepth >= (volumeRoot ? 1 : 3) { walker.skipDescendants() }
                }
            }
        }
        result.apps = apps.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        for path in UserDefaults.standard.stringArray(forKey: "applicationSearchFolders") ?? [] where !isPlainDirectory(URL(fileURLWithPath: path)) {
            result.issues.append(MaintenanceIssue(path: path, message: "自定义位置离线或不可读。"))
        }
        return result
    }

    static func permittedCacheRemoval(_ url: URL) -> Bool {
        let path = url.standardizedFileURL
        guard path == path.resolvingSymlinksInPath().standardizedFileURL else { return false }
        return cacheRules.contains { cacheLocation($0.2) == path }
    }
}
