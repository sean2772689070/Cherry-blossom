import Foundation

public struct DevelopmentManagerUpdate: Codable, Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public var current: String
    public var latest: String?
    public let executable: String
    public let source: String
    public var issue: String?
    public var available: Bool {
        guard issue == nil, let latest else { return false }
        return DevelopmentVersions.newer(latest, than: current, tool: .node)
    }
    public var fingerprint: String? { available ? "manager:" + name + ":" + current + ":" + (latest ?? "") : nil }
}

public enum DevelopmentManagerUpdates {
    static func version(_ path: String, snapshot: DevelopmentSnapshot) throws -> String {
        let result = try DevelopmentCommandRunner.run(DevelopmentCommand(executable: path, arguments: ["--version"]),
            directory: FileManager.default.homeDirectoryForCurrentUser, environment: snapshot.commandEnvironment)
        _ = try result.requireSuccess()
        guard let value = DevelopmentProbe(path: path, versionOutput: result.text, succeeded: true).version else {
            throw DevelopmentError("无法读取管理工具版本。")
        }
        return value
    }

    static func source(_ path: String, name: String) -> String {
        let physical = DevelopmentEnvironment.canonical(path)
        if physical.hasPrefix("/opt/homebrew/Cellar/" + name + "/") || physical.hasPrefix("/usr/local/Cellar/" + name + "/") { return "Homebrew" }
        if physical.hasPrefix(FileManager.default.homeDirectoryForCurrentUser.path + "/") { return "独立安装" }
        return "其他来源"
    }

    static func fetch(snapshot: DevelopmentSnapshot) async -> [DevelopmentManagerUpdate] {
        await withTaskGroup(of: DevelopmentManagerUpdate?.self) { group in
            for name in ["mise", "uv"] {
                guard let executable = snapshot.managers[name] else { continue }
                group.addTask {
                    var item = DevelopmentManagerUpdate(name: name, current: "未知", executable: executable, source: source(executable, name: name))
                    do {
                        item.current = try await Task.detached { try version(executable, snapshot: snapshot) }.value
                        let url = item.source == "Homebrew" ? "https://formulae.brew.sh/api/formula/\(name).json" :
                            (name == "mise" ? "https://api.github.com/repos/jdx/mise/releases/latest" : "https://api.github.com/repos/astral-sh/uv/releases/latest")
                        let data = try await DevelopmentUpdateService.fetchJSON(url)
                        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw DevelopmentError("管理工具版本数据格式无效。") }
                        let value = item.source == "Homebrew" ? (json["versions"] as? [String: Any])?["stable"] as? String : json["tag_name"] as? String
                        guard let value, let latest = DevelopmentVersions.normalized(value, tool: .node), !DevelopmentVersions.isPreview(latest) else {
                            throw DevelopmentError("未找到管理工具的稳定版本。")
                        }
                        item.latest = latest
                    } catch { item.issue = error.localizedDescription }
                    return item
                }
            }
            var result: [DevelopmentManagerUpdate] = []
            for await item in group { if let item { result.append(item) } }
            return result.sorted { $0.name < $1.name }
        }
    }

    static func commands(_ item: DevelopmentManagerUpdate, snapshot: DevelopmentSnapshot) throws -> [DevelopmentCommand] {
        guard ["mise", "uv"].contains(item.name), item.available, let latest = item.latest,
              snapshot.managers[item.name] == item.executable,
              source(item.executable, name: item.name) == item.source else { throw DevelopmentError("管理工具来源或更新清单已变化，请重新检测。") }
        if item.source == "Homebrew" {
            guard let brew = snapshot.managers["brew"] else { throw DevelopmentError("未找到 Homebrew，请使用原安装来源更新。") }
            return [DevelopmentCommand(executable: brew, arguments: ["update"]),
                    DevelopmentCommand(executable: brew, arguments: ["upgrade", "--formula", item.name])]
        }
        guard item.source == "独立安装" else { throw DevelopmentError("该安装来源需使用原安装工具更新。") }
        return [DevelopmentCommand(executable: item.executable, arguments: item.name == "mise" ?
            ["self-update", "--yes", "--no-plugins", latest] : ["self", "update", latest])]
    }
}
