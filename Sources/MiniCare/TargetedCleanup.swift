import Foundation
import Darwin
import MiniCareCore

enum CleanupCategory: String, CaseIterable, Identifiable {
    case application = "应用与系统缓存", privacy = "浏览器隐私", chat = "微信 / QQ"
    var id: String { rawValue }
}

struct CleanupTarget: Identifiable, Sendable {
    var id: String { sourcePaths.joined(separator: "|") }
    let name: String
    let detail: String
    let category: String
    let sourcePaths: [String]
    let urls: [URL]
    let clearContents: Bool
    let runningIDs: Set<String>
    let bytes: Int64
    let skipped: Int
    var identities: [String: FileIdentity] = [:]
}

struct AttachmentRoot: Identifiable, Sendable {
    var id: String { url.path }
    let name: String
    let url: URL
    let runningID: String
    var account = ""
}

struct CleanupScanReport: Sendable {
    var items: [CleanupTarget] = []
    var issues: [MaintenanceIssue] = []
}

enum TargetedCleanup {
    static let pathRulesVersion = "2026-10-29"
    private struct Rule {
        let name: String
        let detail: String
        let category: CleanupCategory
        let paths: [String]
        let contents: Bool
        let runningIDs: Set<String>
    }

    static func location(_ relativePath: String) -> URL? {
        guard !relativePath.hasPrefix("/"), !relativePath.split(separator: "/").contains("..") else { return nil }
        let source = FileServices.home.appendingPathComponent(relativePath).standardizedFileURL
        let resolved = source.resolvingSymlinksInPath().standardizedFileURL
        let migrated = LocalPaths.current.migrationURL(for: relativePath)
        guard resolved.path == source.path || resolved.path == migrated?.path else { return nil }
        return resolved
    }

    private static func rules(apps: [InstalledApp], category: CleanupCategory, issues: inout [MaintenanceIssue]) -> [Rule] {
        var rules: [Rule] = []
        func add(_ name: String, _ detail: String, _ paths: [String], contents: Bool = true, ids: Set<String> = []) {
            rules.append(Rule(name: name, detail: detail, category: category, paths: paths, contents: contents, runningIDs: ids))
        }
        if category == .application {
            var seenIDs = Set<String>()
            for app in apps where seenIDs.insert(app.bundleID).inserted {
                let id = app.bundleID
                guard id.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else { continue }
                add(app.name + " · 缓存", "应用重新运行时会生成缓存，可能需要重新下载资源。", ["Library/Caches/\(id)"], ids: [id])
                add(app.name + " · 容器缓存", "只处理容器中的 Library/Caches，保留应用文档与设置。", ["Library/Containers/\(id)/Data/Library/Caches"], ids: [id])
                add(app.name + " · 日志", "移除后不再保留这些诊断日志。", ["Library/Logs/\(id)"], ids: [id])
            }
            add("用户诊断报告", "系统和应用产生的崩溃、卡顿诊断报告。", ["Library/Logs/DiagnosticReports"])
            add("Xcode 设备日志", "仅清理设备日志，保留归档、模拟器和项目。", ["Library/Developer/Xcode/iOS Device Logs"])
            add("Quick Look 缩略图缓存", "浏览文件时会重新生成预览。", ["Library/Caches/com.apple.QuickLook.thumbnailcache"])
        }
        if category == .chat {
            for (name, id) in [("微信", "com.tencent.xinWeChat"), ("QQ", "com.tencent.qq")] {
                add(name + " · 容器缓存", "请先退出应用。聊天数据库和附件不在这个清理项中。", ["Library/Containers/\(id)/Data/Library/Caches"], ids: [id])
                add(name + " · 普通缓存", "请先退出应用；需要时会重新下载缓存。", ["Library/Caches/\(id)"], ids: [id])
                add(name + " · 日志", "仅处理 Library/Logs 中的诊断日志。", ["Library/Containers/\(id)/Data/Library/Logs"], ids: [id])
            }
        }
        if category == .privacy {
            let browsers = [("Chrome", "Google/Chrome", "com.google.Chrome"), ("Edge", "Microsoft Edge", "com.microsoft.edgemac"), ("Brave", "BraveSoftware/Brave-Browser", "com.brave.Browser"), ("Chromium", "Chromium", "org.chromium.Chromium")]
            for (name, folder, id) in browsers {
                let relative = "Library/Application Support/\(folder)"
                guard let root = location(relative) else { continue }
                var stamp = stat()
                guard lstat(root.path, &stamp) == 0 else {
                    if errno != ENOENT, issues.count < 40 { issues.append(MaintenanceIssue(path: root.path, message: "浏览器配置目录无法访问")) }
                    continue
                }
                let profiles: [URL]
                do { profiles = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) }
                catch { if issues.count < 40 { issues.append(MaintenanceIssue(path: root.path, message: error.localizedDescription)) }; continue }
                for profile in profiles where profile.lastPathComponent == "Default" || profile.lastPathComponent.hasPrefix("Profile ") {
                    guard FileServices.isPlainDirectory(profile) else { continue }
                    let path = relative + "/" + profile.lastPathComponent
                    let title = name + " · " + profile.lastPathComponent
                    add(title + " · 浏览历史", "清除该配置的本地浏览历史；已同步的历史可能由浏览器重新同步。请先退出浏览器。", [path + "/History", path + "/History-wal", path + "/History-shm", path + "/History-journal"], contents: false, ids: [id])
                    add(title + " · Cookie", "会退出部分网站登录；保留密码库与书签。请先退出浏览器。", [path + "/Network/Cookies", path + "/Network/Cookies-wal", path + "/Network/Cookies-shm", path + "/Cookies", path + "/Cookies-wal", path + "/Cookies-shm"], contents: false, ids: [id])
                    add(title + " · 网页缓存", "网页图片和脚本缓存，需要时重新下载。", ["Library/Caches/\(folder)/\(profile.lastPathComponent)/Cache"], ids: [id])
                    add(title + " · 编译缓存", "脚本编译缓存，需要时重新生成。", [path + "/Code Cache"], ids: [id])
                }
            }
            add("Safari · 浏览历史", "清理本机历史数据库；iCloud 同步可能重新带回记录。请先退出 Safari。", ["Library/Safari/History.db", "Library/Safari/History.db-wal", "Library/Safari/History.db-shm"], contents: false, ids: ["com.apple.Safari"])
            add("Safari · Cookie", "会退出部分网站登录；需要相应的系统文件访问权限。", ["Library/Cookies/Cookies.binarycookies", "Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies"], contents: false, ids: ["com.apple.Safari"])
        }
        return rules
    }

    static func scan(apps: [InstalledApp], category: CleanupCategory) -> [CleanupTarget] {
        scanReport(apps: apps, category: category).items
    }
    static func scanReport(apps: [InstalledApp], category: CleanupCategory) -> CleanupScanReport {
        var report = CleanupScanReport(), seen = Set<String>()
        let rules = rules(apps: apps, category: category, issues: &report.issues)
        for rule in rules {
            if Task.isCancelled { break }
            var paths: [String] = [], urls: [URL] = [], size: Int64 = 0, skipped = 0
            var identities: [String: FileIdentity] = [:]
            for relative in rule.paths {
                guard let url = location(relative), !seen.contains(url.path) else { continue }
                var stamp = stat()
                guard lstat(url.path, &stamp) == 0 else {
                    if errno != ENOENT, report.issues.count < 40 { report.issues.append(MaintenanceIssue(path: url.path, message: "无法访问；未按零占用统计，请检查文件权限")) }
                    continue
                }
                if rule.contents {
                    guard FileServices.isPlainDirectory(url) else { continue }
                    let scan = FileServices.scan(url, includeDetails: false); size += scan.total; skipped += scan.skipped
                    for issue in scan.issues where report.issues.count < 40 { report.issues.append(MaintenanceIssue(path: url.path, message: issue)) }
                } else {
                    guard let identity = FileIdentity(url) else { continue }
                    size += identity.bytes; identities[url.path] = identity
                }
                urls.append(url); paths.append(relative); seen.insert(url.path)
            }
            if size > 0 || skipped > 0 {
                report.items.append(CleanupTarget(name: rule.name, detail: rule.detail, category: rule.category.rawValue, sourcePaths: paths, urls: urls, clearContents: rule.contents, runningIDs: rule.runningIDs, bytes: size, skipped: skipped, identities: identities))
            }
        }
        report.items.sort { $0.bytes > $1.bytes }; return report
    }

    static func trash(_ item: CleanupTarget, allowed: [CleanupTarget], move: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) throws {
        guard allowed.contains(where: { $0.id == item.id && $0.urls == item.urls }), item.urls.count == item.sourcePaths.count else { throw AnalysisError("清理项不在本次扫描结果中。") }
        for (relative, url) in zip(item.sourcePaths, item.urls) {
            guard location(relative)?.path == url.path, url.path == url.resolvingSymlinksInPath().standardizedFileURL.path else { throw AnalysisError("清理位置已变化，请重新扫描。") }
            if item.clearContents {
                guard FileServices.isPlainDirectory(url) else { throw AnalysisError("目录已变化，请重新扫描。") }
                let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                for child in children {
                    guard location(relative)?.path == url.path, FileServices.isPlainDirectory(url), child.deletingLastPathComponent().standardizedFileURL.path == url.path else { throw AnalysisError("缓存路径在清理时变化。") }
                    try move(child)
                }
            } else {
                guard let current = FileIdentity(url), item.identities[url.path].map({ $0 == current }) ?? true else { throw AnalysisError("文件已变化，请重新扫描。") }
                try move(url)
            }
        }
    }

    static func attachmentRoots() -> [AttachmentRoot] {
        var results: [AttachmentRoot] = []
        let sources = [("微信", "com.tencent.xinWeChat", "Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files", ["msg/attach", "msg/file", "msg/video"]),
                       ("QQ", "com.tencent.qq", "Library/Containers/com.tencent.qq/Data/Library/Application Support/QQ", ["nt_data/Pic", "nt_data/File", "nt_data/Video"])]
        for (name, id, path, types) in sources {
            guard let root = location(path), let accounts = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { continue }
            var accountNumber = 0
            for account in accounts.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where FileServices.isPlainDirectory(account) {
                let validTypes = types.filter { FileServices.isPlainDirectory(account.appendingPathComponent($0)) }
                guard !validTypes.isEmpty else { continue }
                accountNumber += 1
                for type in validTypes {
                    let relative = path + "/" + account.lastPathComponent + "/" + type
                    guard let url = location(relative), FileServices.isPlainDirectory(url) else { continue }
                    let title: String
                    switch URL(fileURLWithPath: type).lastPathComponent {
                    case "attach", "Pic": title = "图片/附件"
                    case "file", "File": title = "接收文件"
                    default: title = "视频"
                    }
                    results.append(AttachmentRoot(name: "\(name) 账号 \(accountNumber) · \(title)", url: url, runningID: id, account: "\(name) 账号 \(accountNumber)"))
                }
            }
        }
        return results
    }
}
