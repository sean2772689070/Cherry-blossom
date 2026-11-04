import Foundation
import AppKit
import MiniCareCore

/// These scans run only while their management surface is open. Enumeration is
/// shallow for metadata and capped for user-selected installer folders.
enum MaintenanceScans {
    static func protectedIdentifiers(_ inventory: [InstalledApp]) throws -> Set<String> {
        var ids = Set(inventory.map(\.bundleID))
        ids.formUnion(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        for app in inventory {
            try Task.checkCancellation()
            let evidence = UninstallDiscovery.identifierEvidence(app)
            guard evidence.complete else { throw AnalysisError("\(app.name) 的嵌入组件清单未能完整读取或超出预算，无法可靠判断孤立残留；未授权移除。") }
            ids.formUnion(evidence.ids)
        }
        for root in [URL(fileURLWithPath: "/System/Applications"), URL(fileURLWithPath: "/System/Library/CoreServices")] {
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in walker {
                if Task.isCancelled { return ids }
                if url.pathExtension == "app" {
                    if let id = Bundle(url: url)?.bundleIdentifier { ids.insert(id) }
                    walker.skipDescendants()
                } else if url.pathComponents.count - root.pathComponents.count >= 3 { walker.skipDescendants() }
            }
        }
        return ids
    }
    static func orphanID(_ filename: String) -> String? {
        var value = filename
        for suffix in [".savedState", ".plist", ".binarycookies", ".ShipIt"] where value.hasSuffix(suffix) {
            value = String(value.dropLast(suffix.count)); break
        }
        guard UninstallDiscovery.validID(value), !value.hasPrefix("com.apple."), !value.hasPrefix("group."),
              !value.hasPrefix("local.sean.MiniCare"), !value.hasPrefix("com.sean.MiniCare"),
              value.split(separator: ".").count >= 3 else { return nil }
        return value
    }
    static func isProtected(_ id: String, installed: Set<String>) -> Bool {
        installed.contains { candidate in
            candidate == id || id.hasPrefix(candidate + ".") || candidate.hasPrefix(id + ".")
        }
    }
    static func hasRegisteredApplication(_ id: String) -> Bool {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id),
              UninstallDiscovery.exists(url), Bundle(url: url)?.bundleIdentifier == id else { return false }
        return true
    }
    static func managedOrphanLocation(_ url: URL) -> Bool {
        let root = url.deletingLastPathComponent().standardizedFileURL
        let allowed = UninstallDiscovery.supportRoots.flatMap { relative in
            [FileServices.home.appendingPathComponent(relative).resolvingSymlinksInPath().standardizedFileURL,
             LocalPaths.current.migrationURL(for: relative)].compactMap { $0 }
        }
        return allowed.contains(where: { $0.path == root.path }) && orphanID(url.lastPathComponent) != nil
    }
    static func orphans(inventory: [InstalledApp], progress: ScanProgress) -> MaintenanceScan {
        var result = MaintenanceScan()
        let installed: Set<String>
        do { installed = try protectedIdentifiers(inventory) }
        catch { result.cancelled = Task.isCancelled; result.issues.append(MaintenanceIssue(path: "应用归属检查", message: error.localizedDescription)); return result }
        if Task.isCancelled { result.cancelled = true; return result }
        var seen = Set<String>()
        for relative in UninstallDiscovery.supportRoots {
            if Task.isCancelled { result.cancelled = true; break }
            let source = FileServices.home.appendingPathComponent(relative)
            let root = source.resolvingSymlinksInPath().standardizedFileURL
            let migrated = LocalPaths.current.migrationURL(for: relative)
            guard root.path == source.standardizedFileURL.path || root.path == migrated?.path else {
                result.issues.append(MaintenanceIssue(path: source.path, message: "该目录链接到非已知迁移位置，未扫描。")); continue
            }
            guard UninstallDiscovery.exists(root) else { continue }
            progress.set("正在检查 \(relative)…")
            guard let children = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
                result.issues.append(MaintenanceIssue(path: root.path, message: "无法读取；此范围的残留检测不完整。")); continue
            }
            for child in children {
                if Task.isCancelled { result.cancelled = true; break }
                result.visited += 1
                guard result.entries.count < 500 else { result.limited = true; break }
                guard let id = orphanID(child.lastPathComponent), !isProtected(id, installed: installed), !hasRegisteredApplication(id), seen.insert(child.path).inserted,
                      let stamp = MaintenanceIdentity(child), !stamp.isLink,
                      child.standardizedFileURL.path == child.resolvingSymlinksInPath().standardizedFileURL.path else { continue }
                let size = UninstallDiscovery.byteSize(child, stamp: stamp)
                let reason = FileManager.default.isWritableFile(atPath: root.path) ? nil : "当前没有移除权限。"
                result.entries.append(MaintenanceEntry(url: child, kind: .orphan, bytes: size.0, identity: stamp,
                    evidence: "未在当前已挂载搜索位置中发现对应标识 \(id)。离线盘、其他用户或自定义安装位置可能仍有该软件，请逐项核对。",
                    defaultSelected: false, blocked: reason, agentLabel: nil, originalLinkTarget: nil, ownerID: id))
                if size.1 > 0 { result.issues.append(MaintenanceIssue(path: child.path, message: "\(size.1) 项无法读取，容量不完整。")) }
            }
            if result.limited { break }
        }
        result.entries.sort { $0.bytes > $1.bytes }
        return result
    }
    static func mountedImages() -> Set<String>? {
        let values = SystemCommand.plist("/usr/bin/hdiutil", ["info", "-plist"])
        guard let images = values["images"] as? [[String: Any]] else { return nil }
        return Set(images.compactMap { $0["image-path"] as? String }.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path })
    }
    static let installerExtensions: Set<String> = ["dmg", "pkg", "mpkg", "xip"]
    static func installers(root requested: URL, progress: ScanProgress, mountedOverride: Set<String>? = nil) -> MaintenanceScan {
        var result = MaintenanceScan()
        let root = requested.standardizedFileURL
        guard FileServices.isPlainDirectory(root), root.path == root.resolvingSymlinksInPath().standardizedFileURL.path,
              !root.path.hasPrefix("/System"), root.path != "/", root.path != "/Library" else {
            result.issues.append(MaintenanceIssue(path: root.path, message: "请选择可访问的下载或安装包文件夹。")); return result
        }
        let mounted = mountedOverride ?? mountedImages()
        var unreadable = 0
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, _ in unreadable += 1; return true }) else { result.issues.append(MaintenanceIssue(path: root.path, message: "无法遍历这个文件夹。")); return result }
        for case let rawURL as URL in walker {
            if Task.isCancelled { result.cancelled = true; break }
            guard let rawStamp = MaintenanceIdentity(rawURL), !rawStamp.isLink else { continue }
            let url = rawURL.resolvingSymlinksInPath().standardizedFileURL
            guard url.path.hasPrefix(root.path + "/") else { continue }
            result.visited += 1
            if result.visited > 100_000 || result.entries.count >= 1000 { result.limited = true; break }
            if result.visited % 100 == 0 { progress.set("已检查 \(result.visited) 项，发现 \(result.entries.count) 个安装包…") }
            guard let stamp = MaintenanceIdentity(url), !stamp.isLink,
                  url.standardizedFileURL.path == url.resolvingSymlinksInPath().standardizedFileURL.path else { continue }
            let depth = url.pathComponents.count - root.pathComponents.count
            if !installerExtensions.contains(url.pathExtension.lowercased()) {
                if depth >= 4 || url.pathExtension.lowercased() == "app" { walker.skipDescendants() }
                continue
            }
            if FileServices.isPlainDirectory(url) { walker.skipDescendants() }
            let size = UninstallDiscovery.byteSize(url, stamp: stamp)
            let mountedImage = mounted?.contains(url.path) == true
            let mountUnknown = mounted == nil && url.pathExtension.lowercased() == "dmg"
            let reason = mountUnknown ? "无法核实镜像挂载状态，未允许处理；请稍后重新扫描。" : mountedImage ? "磁盘镜像仍在挂载中，请先在访达推出后重新扫描。" : !FileManager.default.isWritableFile(atPath: url.deletingLastPathComponent().path) ? "当前没有移除权限。" : nil
            result.entries.append(MaintenanceEntry(url: url, kind: .installer, bytes: size.0, identity: stamp,
                evidence: "\(url.pathExtension.uppercased()) 安装文件 · 修改于 \(Date(timeIntervalSince1970: Double(stamp.seconds)).formatted(date: .abbreviated, time: .omitted))；清理前确认仍可重新下载。",
                defaultSelected: false, blocked: reason, agentLabel: nil, originalLinkTarget: nil))
            if size.1 > 0 { result.issues.append(MaintenanceIssue(path: url.path, message: "\(size.1) 项无法读取，容量不完整。")) }
        }
        if unreadable > 0 { result.issues.append(MaintenanceIssue(path: root.path, message: "\(unreadable) 个位置无法读取，扫描不完整。")) }
        result.entries.sort { $0.bytes > $1.bytes }
        return result
    }
}
