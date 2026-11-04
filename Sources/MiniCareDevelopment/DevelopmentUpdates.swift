import Foundation
import Darwin

public enum DevelopmentReleaseChannel: String, Codable, CaseIterable, Sendable {
    case lts, stable, preview
    public var title: String {
        switch self { case .lts: "LTS 长期支持版"; case .stable: "稳定版"; case .preview: "预览版" }
    }
}

public struct DevelopmentRelease: Codable, Equatable, Identifiable, Sendable {
    public var id: String { channel.rawValue + ":" + version }
    public let version: String
    public let channel: DevelopmentReleaseChannel
}

public struct DevelopmentToolUpdates: Codable, Sendable, Identifiable {
    public var id: String { tool.rawValue }
    public let tool: DevelopmentTool
    public var current: String
    public var releases: [DevelopmentRelease] = []
    public var issue: String?
    public var checkedAt = Date()
    public var recommended: DevelopmentRelease? {
        guard issue == nil else { return nil }
        let target = releases.first { $0.channel == .lts } ?? releases.first { $0.channel == .stable }
        guard let target, DevelopmentVersions.newer(target.version, than: current, tool: tool) else { return nil }
        return target
    }
    public var fingerprint: String? { recommended.map { tool.rawValue + ":" + current + ":" + $0.id } }
    public func canUpdate(to release: DevelopmentRelease) -> Bool {
        issue == nil && DevelopmentVersions.newer(release.version, than: current, tool: tool)
    }
}

public struct DevelopmentUpdateReport: Codable, Sendable {
    public var checkedAt = Date()
    public var tools: [DevelopmentToolUpdates] = []
    public var issues: [String] = []
    public var managers: [DevelopmentManagerUpdate]? = nil
    public var catalogNeedsRefresh: Bool? = nil
    public var updateCount: Int { tools.filter { $0.recommended != nil }.count + (managers ?? []).filter(\.available).count }
    public var fingerprints: [String] { (tools.compactMap(\.fingerprint) + (managers ?? []).compactMap(\.fingerprint)).sorted() }
    public var cacheDuration: TimeInterval {
        if catalogNeedsRefresh == true { return 0 }
        return tools.contains { $0.issue != nil } || (managers ?? []).contains { $0.issue != nil } || !issues.isEmpty ? 3600 : 24 * 3600
    }
    public func matches(_ environment: DevelopmentEnvironment) -> DevelopmentToolUpdates? {
        let current = environment.configuredVersions.first ?? environment.probe?.version
        return tools.first { $0.tool == environment.tool && $0.current == current }
    }
}

struct DevelopmentRemoteVersion: Decodable, Sendable {
    let version: String
    let prerelease: Bool?
}

enum DevelopmentVersions {
    static func normalized(_ text: String, tool: DevelopmentTool) -> String? {
        var text = text
        if tool == .java {
            if text.hasPrefix("zulu-") { text = String(text.dropFirst(5)) }
            else if let range = text.range(of: #"^[a-z][a-z0-9]*-"#, options: .regularExpression) { text.removeSubrange(range) }
        }
        if text.hasPrefix("v") { text.removeFirst() }
        guard text.range(of: #"^\d+\.\d+(?:\.\d+)*(?:[-+.a-zA-Z0-9]*)$"#, options: .regularExpression) != nil else { return nil }
        return text
    }
    static func numbers(_ text: String, tool: DevelopmentTool) -> [Int]? {
        guard let value = normalized(text, tool: tool), let range = value.range(of: #"^\d+(?:\.\d+)*"#, options: .regularExpression) else { return nil }
        return value[range].split(separator: ".").compactMap { Int($0) }
    }
    static func isPreview(_ text: String, reported: Bool? = nil) -> Bool {
        reported == true || text.range(of: #"(?i)(?:alpha|beta|preview|nightly|canary|snapshot|dev|rc|(?:^|[-.])ea(?:$|[-.])|\d[ab]\d)"#, options: .regularExpression) != nil
    }
    static func newer(_ candidate: String, than current: String, tool: DevelopmentTool) -> Bool {
        guard let a = numbers(candidate, tool: tool), let b = numbers(current, tool: tool) else { return false }
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0, y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        if isPreview(candidate) != isPreview(current) { return !isPreview(candidate) }
        return normalized(candidate, tool: tool)?.compare(normalized(current, tool: tool) ?? "", options: .numeric) == .orderedDescending
    }
    static func sameVendor(_ version: String, current: String, tool: DevelopmentTool) -> Bool {
        guard tool == .java else { return true }
        func vendor(_ value: String) -> String {
            value.range(of: #"^[a-z][a-z0-9]*-"#, options: .regularExpression).map { String(value[$0]) } ?? ""
        }
        return vendor(version) == vendor(current)
    }
    static func latest(_ versions: [DevelopmentRemoteVersion], tool: DevelopmentTool, current: String) -> [DevelopmentRelease] {
        let filtered = versions.filter { normalized($0.version, tool: tool) != nil && sameVendor($0.version, current: current, tool: tool) }
        var result: [DevelopmentRelease] = []
        for channel in [DevelopmentReleaseChannel.stable, .preview] {
            let values = filtered.filter { isPreview($0.version, reported: $0.prerelease) == (channel == .preview) }
            if let latest = values.max(by: { newer($1.version, than: $0.version, tool: tool) }) {
                result.append(DevelopmentRelease(version: latest.version, channel: channel))
            }
        }
        if let stable = result.first(where: { $0.channel == .stable }) {
            result.removeAll { $0.channel == .preview && !newer($0.version, than: stable.version, tool: tool) }
        }
        return result
    }

    static func nodeReleases(_ data: Data, available: Set<String>) throws -> [DevelopmentRelease] {
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw DevelopmentError("Node 官方发布数据格式无效。") }
        var groups: [DevelopmentReleaseChannel: [String]] = [:]
        for row in rows {
            guard let raw = row["version"] as? String, let version = normalized(raw, tool: .node), available.contains(version),
                  let files = row["files"] as? [String], files.contains("osx-arm64-tar") else { continue }
            let channel: DevelopmentReleaseChannel = isPreview(version) ? .preview : (row["lts"] as? String)?.isEmpty == false ? .lts : .stable
            groups[channel, default: []].append(version)
            if channel == .lts { groups[.stable, default: []].append(version) }
        }
        let releases = DevelopmentReleaseChannel.allCases.compactMap { channel -> DevelopmentRelease? in
            groups[channel]?.max(by: { newer($1, than: $0, tool: .node) }).map { DevelopmentRelease(version: $0, channel: channel) }
        }
        guard releases.contains(where: { $0.channel == .lts }) else { throw DevelopmentError("无法确认可由 mise 安装的 Node LTS；本次不推荐更新。") }
        return releases
    }

    static func zuluLTS(_ data: Data, available: Set<String>) throws -> DevelopmentRelease? {
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw DevelopmentError("Zulu 官方支持周期数据格式无效。") }
        let versions = rows.compactMap { row -> String? in
            guard let numbers = row["distro_version"] as? [Int] else { return nil }
            let version = "zulu-" + numbers.map(String.init).joined(separator: ".")
            return available.contains(version) ? version : nil
        }
        return versions.max(by: { newer($1, than: $0, tool: .java) }).map { DevelopmentRelease(version: $0, channel: .lts) }
    }

    static func pythonVersions(_ records: [UVDevelopmentVersion], ownedPaths: Set<String>, home: URL) -> [DevelopmentRemoteVersion] {
        records.filter {
            $0.implementation == "cpython" && ($0.variant == nil || $0.variant == "default") &&
            ($0.url != nil || $0.path.map { ownedPaths.contains(DevelopmentEnvironment.canonical(DevelopmentScanner.resolvePath($0, relativeTo: home))) } == true)
        }.map { DevelopmentRemoteVersion(version: $0.version, prerelease: nil) }
    }
}

public enum DevelopmentUpdateStorage {
    public static var defaults: UserDefaults { UserDefaults(suiteName: "local.sean.MiniCare.development")! }
    public static var automatic: Bool {
        get { defaults.object(forKey: "automatic") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "automatic") }
    }
    public static var reportURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MiniCare/development-updates.json")
    }
    public static func load() -> DevelopmentUpdateReport? {
        guard let data = try? Data(contentsOf: reportURL), data.count <= 2 * 1024 * 1024 else { return nil }
        return try? JSONDecoder().decode(DevelopmentUpdateReport.self, from: data)
    }
    static func save(_ report: DevelopmentUpdateReport) throws {
        try FileManager.default.createDirectory(at: reportURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(report).write(to: reportURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: reportURL.path)
        defaults.set(report.updateCount, forKey: "updateCount")
        defaults.set(report.fingerprints, forKey: "fingerprints")
        let titles = report.tools.compactMap { tool in tool.recommended.map { tool.tool.title + " → " + $0.version + "（" + $0.channel.title + "）" } }
        defaults.set(titles + (report.managers ?? []).filter(\.available).map { $0.name + " → " + ($0.latest ?? "") }, forKey: "updateTitles")
        defaults.set(report.checkedAt.timeIntervalSince1970, forKey: "lastCheck")
        defaults.set(report.checkedAt.addingTimeInterval(report.cacheDuration).timeIntervalSince1970, forKey: "nextCheck")
    }
    static func reconcile(_ snapshot: DevelopmentSnapshot) {
        guard var report = load() else { return }
        report.tools = report.tools.compactMap { old in
            guard let environment = snapshot.environments.first(where: { $0.tool == old.tool }),
                  let current = environment.configuredVersions.first ?? environment.probe?.version else { return nil }
            var value = old; value.current = current; return value
        }
        try? save(report)
    }
}

public actor DevelopmentUpdateService {
    public static let shared = DevelopmentUpdateService()
    private var checking = false

    public func check(snapshot: DevelopmentSnapshot, force: Bool = false) async throws -> DevelopmentUpdateReport {
        if !force, let cached = DevelopmentUpdateStorage.load(), cached.managers != nil, Date().timeIntervalSince(cached.checkedAt) < cached.cacheDuration,
           Self.sameToolset(cached, snapshot: snapshot),
           (cached.managers ?? []).allSatisfy({ item in
               guard snapshot.managers[item.name] == item.executable else { return false }
               return (try? DevelopmentManagerUpdates.version(item.executable, snapshot: snapshot)) == item.current
           }),
           cached.tools.allSatisfy({ item in snapshot.environments.contains { $0.tool == item.tool && ( $0.configuredVersions.first ?? $0.probe?.version ) == item.current } }) { return cached }
        guard !checking else { throw DevelopmentError("正在检测更新，请稍后刷新。") }
        guard !(try DevelopmentJobStore.shared.load()).contains(where: { $0.status.active }) else {
            throw DevelopmentError("后台更新队列正在运行，完成后再检测版本目录。")
        }
        guard snapshot.issues.isEmpty else { throw DevelopmentError("本机环境检测不完整，请先刷新环境清单。") }
        checking = true
        defer { checking = false }
        // Serialize the foreground and short-lived background checker across processes.
        let lockURL = DevelopmentUpdateStorage.reportURL.deletingLastPathComponent().appendingPathComponent("development-updates.lock")
        try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DevelopmentError("无法创建更新检测锁。") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw DevelopmentError("后台正在检测更新，请稍后刷新。") }
        let queueGeneration = (try? FileManager.default.attributesOfItem(atPath: DevelopmentJobStore.shared.queueURL.path))?[.modificationDate] as? Date
        var report = DevelopmentUpdateReport()
        report.managers = await DevelopmentManagerUpdates.fetch(snapshot: snapshot)
        let environments = snapshot.environments.filter { $0.managed && !$0.externalDependency && $0.isPresent && ($0.tool == .python || $0.configuredVersions.count == 1) }
        // At most three remote manager queries at once; never install during detection.
        for start in stride(from: 0, to: environments.count, by: 3) {
            let batch = Array(environments[start..<min(environments.count, start + 3)])
            let results = await withTaskGroup(of: DevelopmentToolUpdates.self) { group in
                for environment in batch {
                    group.addTask { await Self.fetch(environment: environment, snapshot: snapshot) }
                }
                var values: [DevelopmentToolUpdates] = []
                for await value in group { values.append(value) }
                return values
            }
            report.tools += results
        }
        report.tools.sort { $0.tool.rawValue < $1.tool.rawValue }
        report.checkedAt = Date()
        let currentGeneration = (try? FileManager.default.attributesOfItem(atPath: DevelopmentJobStore.shared.queueURL.path))?[.modificationDate] as? Date
        guard queueGeneration == currentGeneration else { throw DevelopmentError("检测期间有后台任务变更，已丢弃旧结果；请在队列完成后重新检测。") }
        try DevelopmentUpdateStorage.save(report)
        return report
    }

    static func sameToolset(_ report: DevelopmentUpdateReport, snapshot: DevelopmentSnapshot) -> Bool {
        let expected = Set(snapshot.environments.filter { $0.managed && !$0.externalDependency && $0.isPresent && ($0.tool == .python || $0.configuredVersions.count == 1) }.map(\.tool))
        let managers = Set(["mise", "uv"].filter { snapshot.managers[$0] != nil })
        return expected == Set(report.tools.map(\.tool)) && managers == Set((report.managers ?? []).map(\.name))
    }

    private static func fetch(environment: DevelopmentEnvironment, snapshot: DevelopmentSnapshot) async -> DevelopmentToolUpdates {
        let tool = environment.tool, current = environment.configuredVersions.first ?? environment.probe?.version ?? ""
        var result = DevelopmentToolUpdates(tool: tool, current: current)
        do {
            let manager = tool.manager.rawValue
            guard let path = snapshot.managers[manager] else { throw DevelopmentError("未找到 \(manager)。") }
            let arguments = tool == .python ? ["python", "list", "--all-versions", "--output-format", "json"] : ["ls-remote", tool.rawValue, "--json", "--prerelease"]
            let command = DevelopmentCommand(executable: path, arguments: arguments)
            var env = snapshot.commandEnvironment
            env["MISE_FETCH_REMOTE_VERSIONS_CACHE"] = "0s"
            let commandEnv = env
            let data = try await Task.detached(priority: .utility) {
                try DevelopmentCommandRunner.run(command, directory: FileManager.default.homeDirectoryForCurrentUser,
                                                 environment: commandEnv, timeout: 45).requireSuccess()
            }.value
            let versions: [DevelopmentRemoteVersion]
            if tool == .python {
                let records = try JSONDecoder().decode([UVDevelopmentVersion].self, from: data)
                let owned = Set((snapshot.environments.first { $0.tool == .python }?.installations ?? []).filter { $0.source == "uv" }.map { DevelopmentEnvironment.canonical($0.path) })
                versions = DevelopmentVersions.pythonVersions(records, ownedPaths: owned, home: FileManager.default.homeDirectoryForCurrentUser)
            } else { versions = try JSONDecoder().decode([DevelopmentRemoteVersion].self, from: data) }
            if tool == .node {
                let official = try await fetchJSON("https://nodejs.org/download/release/index.json")
                result.releases = try DevelopmentVersions.nodeReleases(official, available: Set(versions.map(\.version)))
            } else {
                result.releases = DevelopmentVersions.latest(versions, tool: tool, current: current)
                if tool == .java, current.hasPrefix("zulu-") {
                    let metadata = try await fetchJSON("https://api.azul.com/metadata/v1/zulu/packages/?os=macos&arch=aarch64&archive_type=tar.gz&java_package_type=jdk&release_status=ga&availability_types=CA&support_term=lts&latest=true")
                    if let lts = try DevelopmentVersions.zuluLTS(metadata, available: Set(versions.map(\.version))) { result.releases.insert(lts, at: 0) }
                }
                if tool == .dotnet {
                    let metadata = try await fetchJSON("https://builds.dotnet.microsoft.com/dotnet/release-metadata/releases-index.json")
                    if let index = try JSONSerialization.jsonObject(with: metadata) as? [String: Any], let rows = index["releases-index"] as? [[String: Any]] {
                        let ltsLines = Set(rows.filter { ($0["release-type"] as? String)?.lowercased() == "lts" && ($0["support-phase"] as? String) != "eol" }.compactMap { $0["channel-version"] as? String })
                        let supported = versions.filter { version in
                            let line = version.version.split(separator: ".").prefix(2).joined(separator: ".")
                            return ltsLines.contains(line) && !DevelopmentVersions.isPreview(version.version, reported: version.prerelease)
                        }
                        if let release = DevelopmentVersions.latest(supported, tool: tool, current: current).first {
                            result.releases.insert(DevelopmentRelease(version: release.version, channel: .lts), at: 0)
                        }
                    } else { throw DevelopmentError(".NET 官方支持周期数据格式无效。") }
                }
            }
            guard !result.releases.isEmpty else { throw DevelopmentError("管理工具未返回可识别的精确版本。") }
        } catch { result.issue = error.localizedDescription; result.releases = [] }
        return result
    }

    static func fetchJSON(_ url: String) async throws -> Data {
        var request = URLRequest(url: URL(string: url)!)
        request.timeoutInterval = 25; request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200, data.count <= 4 * 1024 * 1024 else {
            throw DevelopmentError("官方版本元数据请求失败，请稍后重试。")
        }
        return data
    }
}
