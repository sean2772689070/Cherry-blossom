import Foundation
import Darwin

struct JunkRule: Sendable {
    enum Content: Sendable { case chromium, npmContent, goContent, clangModule, crashJSON, crashText }
    let id: String
    let title: String
    let category: JunkCategory
    let relativeRoot: String
    let pattern: String
    let minimumDays: Int
    let impact: String
    let bundleIDs: Set<String>
    let processes: Set<String>
    var content = Content.chromium
    func matches(_ relative: String) -> Bool { relative.range(of: pattern, options: .regularExpression) != nil }
}
public enum SafeJunkPolicy {
    public static let version = "2026-10-30.1"
    public static let maximumResults = 3000
    public static let maximumVisited = 200_000
    static func rules(_ environment: JunkEnvironment) -> [JunkRule] {
        var rules: [JunkRule] = []
        let browsers = [("chrome", "Chrome", "Google/Chrome", "com.google.Chrome", "Google Chrome"), ("edge", "Edge", "Microsoft Edge", "com.microsoft.edgemac", "Microsoft Edge"), ("brave", "Brave", "BraveSoftware/Brave-Browser", "com.brave.Browser", "Brave Browser"), ("chromium", "Chromium", "Chromium", "org.chromium.Chromium", "Chromium")]
        for (key, title, path, id, process) in browsers {
            let base = "Library/Caches/" + path
            let root = environment.home.appendingPathComponent(base)
            // Only known profile names in the *Caches* tree. Application Support is never a scan root.
            var profiles: [String] = []
            if let directory = opendir(root.path) {
                defer { closedir(directory) }
                var visited = 0
                while let entry = readdir(directory), visited < 1024 {
                    visited += 1
                    let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                        pointer.withMemoryRebound(to: CChar.self, capacity: 1024) { String(cString: $0) }
                    }
                    if name == "Default" || name.range(of: #"^Profile [0-9]{1,4}$"#, options: .regularExpression) != nil { profiles.append(name) }
                    if profiles.count == 64 { break }
                }
                profiles.sort()
            }
            for profile in profiles {
                let preferred = root.appendingPathComponent(profile).appendingPathComponent("Cache/Cache_Data")
                for suffix in [FileManager.default.fileExists(atPath: preferred.path) ? "Cache/Cache_Data" : "Cache"] {
                    rules.append(JunkRule(id: "\(key).\(profile).\(suffix)", title: title + " · " + profile + " 网页缓存", category: .browser, relativeRoot: base + "/" + profile + "/" + suffix,
                        pattern: #"^[a-f0-9]{16}_[01]$"#, minimumDays: 7,
                        impact: "网页图片与脚本需要重新下载；保留 Cookie、历史、密码、书签与浏览器数据库。离线内容可能需要重新联网。", bundleIDs: [id], processes: [process]))
                }
            }
        }
        rules.append(JunkRule(id: "npm.content", title: "npm 下载内容缓存", category: .developer, relativeRoot: ".npm/_cacache/content-v2/sha512", pattern: #"^[a-f0-9]{2}/[a-f0-9]{2}/[a-f0-9]{124}$"#, minimumDays: 30, impact: "依赖可能需要重新下载；离线安装可能失败。保留项目、node_modules、配置与缓存索引。", bundleIDs: [], processes: ["npm", "node", "npx", "pnpm", "yarn", "bun"], content: .npmContent))
        rules.append(JunkRule(id: "go.build", title: "Go 编译缓存", category: .developer, relativeRoot: "Library/Caches/go-build", pattern: #"^[a-f0-9]{2}/[a-f0-9]{64}-d$"#, minimumDays: 14, impact: "下次构建可能重新编译；保留源代码、模块下载、安装的工具与 fuzz 语料。", bundleIDs: [], processes: ["go", "compile", "link", "gopls"], content: .goContent))
        rules.append(JunkRule(id: "xcode.modules", title: "Xcode Clang 模块缓存", category: .developer, relativeRoot: "Library/Developer/Xcode/DerivedData/ModuleCache.noindex", pattern: #"^[A-Za-z0-9_-]{1,100}/[A-Za-z0-9_.+-]{1,200}\.pcm$"#, minimumDays: 14, impact: "下次编译重新生成模块；保留项目、构建产物、Archives、dSYM、模拟器与设备支持。", bundleIDs: ["com.apple.dt.Xcode"], processes: ["Xcode", "xcodebuild", "clang", "swift", "swift-frontend", "SourceKitService"], content: .clangModule))
        rules.append(JunkRule(id: "crash.ips", title: "过期应用崩溃报告", category: .diagnostics, relativeRoot: "Library/Logs/DiagnosticReports", pattern: #"^[^/]{1,240}\.ips$"#, minimumDays: 30, impact: "移走所选旧诊断报告，未来排查旧故障时需先从操作记录恢复；最近30天报告保留。", bundleIDs: [], processes: ["ReportCrash", "diagnosticd"], content: .crashJSON))
        rules.append(JunkRule(id: "crash.text", title: "过期应用崩溃报告", category: .diagnostics, relativeRoot: "Library/Logs/DiagnosticReports", pattern: #"^[^/]{1,240}\.crash$"#, minimumDays: 30, impact: "移走所选旧诊断报告；最近30天报告、系统日志与其他类型日志保留。", bundleIDs: [], processes: ["ReportCrash", "diagnosticd"], content: .crashText))
        return rules
    }
    static func protectedName(_ url: URL) -> Bool {
        let components = url.pathComponents.map { $0.lowercased() }
        let names: Set<String> = ["documents", "desktop", "downloads", "pictures", "movies", "music", "application support", "mobile documents", "clouddocs", "backups", "backup", "archives", "autosave information", "autosave", "session storage", "local storage", "indexeddb", "databases", "keychains", "passwords", "bookmarks", "history", "cookies", "node_modules", ".git", ".svn", ".hg", "userdata", "user data"]
        if components.contains(where: { names.contains($0) || $0.hasSuffix(".photoslibrary") || $0.hasSuffix(".photolibrary") || $0.hasSuffix(".backupdb") || $0.hasSuffix(".sparsebundle") }) { return true }
        let ext = url.pathExtension.lowercased()
        return ["db", "sqlite", "sqlite3", "mdb", "db-wal", "db-shm", "key", "pem", "p12", "pfx", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pdf", "pages", "numbers", "keynote", "txt", "md", "json", "csv", "jpg", "jpeg", "png", "heic", "mov", "mp4", "zip", "dmg", "pkg", "bak", "backup", "alias", "webloc", "swift", "py", "js", "ts", "c", "h"].contains(ext)
    }
}
