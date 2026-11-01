import Foundation
import Darwin
import CNativeSensors

public final class JunkScanProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var value = "准备检查垃圾规则…"
    public init() {}
    public func set(_ text: String) { lock.lock(); value = text; lock.unlock() }
    public func get() -> String { lock.lock(); defer { lock.unlock() }; return value }
}
private final class JunkScanSession {
    let environment: JunkEnvironment
    let protection: JunkProtectionSettings
    let activity: JunkActivity
    let now: Date
    let days: Int
    let progress: JunkScanProgress?
    var result = JunkScanResult()
    var rule: JunkRule!
    var root: URL!
    var rootIdentity: JunkFileIdentity!
    var seen = Set<String>()
    let deadline = ProcessInfo.processInfo.systemUptime + 30
    init(environment: JunkEnvironment, protection: JunkProtectionSettings, activity: JunkActivity, now: Date, days: Int, progress: JunkScanProgress?) {
        self.environment = environment; self.protection = protection; self.activity = activity; self.now = now; self.days = days; self.progress = progress
    }
    func issue(_ text: String) { result.skipped += 1; if result.issues.count < 30 { result.issues.append(text) } }
    func accept(_ entry: MCFileWalkEntry) -> Bool {
        if Task.isCancelled { result.cancelled = true; return false }
        if result.visited >= SafeJunkPolicy.maximumVisited || result.candidates.count >= SafeJunkPolicy.maximumResults || ProcessInfo.processInfo.systemUptime >= deadline { result.limited = true; return false }
        result.visited += 1
        if entry.error != 0 { issue(String(cString: entry.path) + "：" + String(cString: strerror(entry.error))); return true }
        guard entry.regular != 0, let path = entry.path else { return true }
        let url = URL(fileURLWithPath: String(cString: path))
        guard SafeJunkPolicy.permittedShape(url, rule: rule, environment: environment), !protection.protects(url) else { result.protected += 1; return true }
        guard !seen.contains(url.path), let stamp = JunkFileIdentity(at: url), stamp.regular, stamp.owner == environment.uid, stamp.links == 1, stamp.bytes > 0 else { result.protected += 1; return true }
        let minimumDays = max(days, rule.minimumDays)
        guard now.timeIntervalSince(stamp.lastUse) >= Double(minimumDays) * 86400, !SafeJunkPolicy.hasUserMetadata(url) else { result.protected += 1; return true }
        do {
            let lease = try JunkFileLease(url: url, root: root, environment: environment)
            guard lease.rootIdentity.sameObject(rootIdentity), lease.identity == stamp, SafeJunkPolicy.contentMatches(lease.fileDescriptor, url: url, rule: rule, deadline: deadline) else { result.protected += 1; return true }
            var afterRead = stat()
            guard fstat(lease.fileDescriptor, &afterRead) == 0, stamp.sameContent(JunkFileIdentity(afterRead)) else { result.protected += 1; return true }
            try lease.verifyLocation()
            let blocked = !activity.reliable ? "无法核实运行中进程，本次只展示不允许处理" : !activity.bundleIDs.isDisjoint(with: rule.bundleIDs) || activity.processNames.contains(where: { process in rule.processes.contains { process == $0 || process.hasPrefix($0 + " ") } }) ? "对应软件或构建进程正在运行，请退出后重新扫描" : nil
            result.candidates.append(JunkCandidate(url: url, ruleID: rule.id, title: rule.title, category: rule.category, reason: "精确缓存位置 + 已识别文件结构 + 至少\(minimumDays)天未修改/访问", impact: rule.impact, identity: JunkFileIdentity(afterRead), rootIdentity: rootIdentity, originalLastUse: stamp.lastUse, allocatedBytes: max(0, entry.allocated_bytes), minimumDays: minimumDays, ownerBundleIDs: rule.bundleIDs, ownerProcessNames: rule.processes, blocked: blocked))
            seen.insert(url.path)
        } catch { result.protected += 1; if result.issues.count < 30 { result.issues.append(url.path + "：" + error.localizedDescription) } }
        if result.visited % 100 == 0 { progress?.set("已检查 \(result.visited.formatted()) 项 · 识别 \(result.candidates.count) 个候选文件 · 其余保留") }
        return true
    }
}
public enum SafeJunkScanner {
    public static func scan(environment: JunkEnvironment = .init(), protection: JunkProtectionSettings = .init(), activity: JunkActivity = .init(), categories: Set<JunkCategory> = Set(JunkCategory.allCases), minimumDays: Int = 30, now: Date = Date(), progress: JunkScanProgress? = nil) -> JunkScanResult {
        let session = JunkScanSession(environment: environment, protection: protection, activity: activity, now: now, days: max(7, minimumDays), progress: progress)
        guard SafeJunkPolicy.isPhysicalPath(environment.home) else { session.issue("用户目录包含链接，未自动扩大扫描范围。"); return session.result }
        for rule in SafeJunkPolicy.rules(environment) where categories.contains(rule.category) {
            if Task.isCancelled { session.result.cancelled = true; break }
            let root = environment.home.appendingPathComponent(rule.relativeRoot)
            if protection.protects(root) { session.result.protected += 1; continue }
            var stamp = stat()
            guard lstat(root.path, &stamp) == 0 else { if errno != ENOENT { session.issue(root.path + "：无法访问，未按零垃圾统计") }; continue }
            guard stamp.st_mode & S_IFMT == S_IFDIR, stamp.st_uid == environment.uid, stamp.st_mode & 0o022 == 0, SafeJunkPolicy.isPhysicalPath(root) else { session.issue(root.path + "：迁移链接、归属或权限不符合规则，已保留"); continue }
            session.rule = rule; session.root = root; session.rootIdentity = JunkFileIdentity(stamp)
            progress?.set("检查 " + rule.title)
            let status = root.path.withCString { path in
                mc_walk_files(path, { entry, context in
                    guard let entry, let context else { return false }
                    return autoreleasepool { Unmanaged<JunkScanSession>.fromOpaque(context).takeUnretainedValue().accept(entry.pointee) }
                }, Unmanaged.passUnretained(session).toOpaque())
            }
            if status < 0 { session.issue(root.path + "：无法遍历，内容保留") }
            if session.result.cancelled || session.result.limited { break }
        }
        session.result.candidates.sort { $0.allocatedBytes == $1.allocatedBytes ? $0.url.path < $1.url.path : $0.allocatedBytes > $1.allocatedBytes }
        session.progress?.set("扫描完成 · \(session.result.candidates.count) 个候选文件，默认不选择")
        return session.result
    }
}
