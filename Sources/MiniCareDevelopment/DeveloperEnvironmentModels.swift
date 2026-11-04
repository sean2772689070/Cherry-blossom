import Foundation

public enum DevelopmentManager: String, Codable, Sendable {
    case mise, uv, xcode = "Xcode", system = "系统"
}

public enum DevelopmentTool: String, CaseIterable, Codable, Identifiable, Sendable {
    case node, bun, python, go, java, rust, dotnet, ruby, kotlin, swift, clang, perl
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .node: "JavaScript · Node.js"
        case .bun: "JavaScript · Bun"
        case .python: "Python"
        case .go: "Go"
        case .java: "Java"
        case .rust: "Rust"
        case .dotnet: "C# / .NET"
        case .ruby: "Ruby"
        case .kotlin: "Kotlin"
        case .swift: "Swift"
        case .clang: "C / C++ / Objective-C"
        case .perl: "Perl"
        }
    }
    public var manager: DevelopmentManager {
        switch self {
        case .python: .uv
        case .swift, .clang: .xcode
        case .perl: .system
        default: .mise
        }
    }
    public var command: String {
        switch self {
        case .python: "python3"
        case .rust: "rustc"
        default: rawValue
        }
    }
    public var versionArguments: [String] {
        switch self {
        case .go: ["version"]
        case .java, .kotlin: ["-version"]
        case .perl: ["-e", "printf \"Perl %vd\\n\", $^V;"]
        default: ["--version"]
        }
    }
    public var executableRelativePath: String {
        switch self {
        case .kotlin: "kotlinc/bin/kotlin"
        case .dotnet: "dotnet"
        default: "bin/" + command
        }
    }
}

public struct DevelopmentInstallation: Codable, Identifiable, Equatable, Sendable {
    public var id: String { source + ":" + path + ":" + version }
    public let version: String
    public let path: String
    public let source: String
    public let selectable: Bool
}

public struct DevelopmentProbe: Codable, Equatable, Sendable {
    public let path: String
    public let versionOutput: String
    public let succeeded: Bool
    public var version: String? {
        let text: String
        if let swift = versionOutput.range(of: "Swift version ") { text = String(versionOutput[swift.upperBound...]) }
        else { text = versionOutput }
        return text.range(of: #"\d+\.\d+(?:\.\d+)*(?:[-+][a-zA-Z0-9.-]+)?"#, options: .regularExpression).map { String(text[$0]) }
    }
}

struct MiseDevelopmentVersion: Decodable, Sendable {
    let version: String
    let requestedVersion: String?
    let installPath: String?
    let installed: Bool
    let active: Bool
    enum CodingKeys: String, CodingKey {
        case version, installed, active
        case requestedVersion = "requested_version", installPath = "install_path"
    }
}

struct UVDevelopmentVersion: Decodable, Sendable {
    let version: String
    let path: String?
    let implementation: String
    let variant: String?
    let url: String?
}

public struct DevelopmentEnvironment: Codable, Identifiable, Sendable {
    public var id: String { tool.rawValue }
    public let tool: DevelopmentTool
    public var installations: [DevelopmentInstallation] = []
    public var configuredVersions: [String] = []
    public var requestedVersions: [String] = []
    public var probe: DevelopmentProbe?
    public var expectedExecutable: String?
    public var issues: [String] = []

    public var selectableVersions: [String] {
        Array(Set(installations.filter(\.selectable).map(\.version))).sorted { $0.compare($1, options: .numeric) == .orderedDescending }
    }
    public var suggestedVersion: String? {
        configuredVersions.first.flatMap { selectableVersions.contains($0) ? $0 : nil } ??
        probe?.version.flatMap { selectableVersions.contains($0) ? $0 : nil } ?? selectableVersions.first
    }
    public var defaultVersion: String { configuredVersions.isEmpty ? "尚未设置" : configuredVersions.joined(separator: "、") }
    public var isPresent: Bool { !installations.isEmpty || probe?.succeeded == true || !configuredVersions.isEmpty }
    public var managed: Bool { tool.manager == .mise || tool.manager == .uv }
    public var externalDependency: Bool {
        guard configuredVersions.isEmpty, let probe else { return false }
        return installations.contains { $0.source.contains("依赖保留") && Self.canonical($0.path) == Self.canonical(probe.path) }
    }
    public var hasRuntimeMismatch: Bool {
        guard configuredVersions.count == 1, let expectedExecutable, let probe, probe.succeeded else { return false }
        if tool == .rust { return probe.version != configuredVersions[0] || Self.canonical(probe.path) != Self.canonical(expectedExecutable) }
        if tool == .dotnet { return probe.version != configuredVersions[0] }
        return Self.canonical(probe.path) != Self.canonical(expectedExecutable)
    }

    public mutating func evaluate(pythonInMise: Bool = false, rustupDefault: String? = nil) {
        guard managed, isPresent, !externalDependency else { return }
        if configuredVersions.count != 1 {
            issues.append(configuredVersions.isEmpty ? "尚未通过 \(tool.manager.rawValue) 设置唯一全局默认版本。" : "全局配置启用了多个版本，请选择一个默认版本。")
        }
        if tool.manager == .mise, configuredVersions.count == 1, requestedVersions != configuredVersions {
            issues.append("默认版本尚未精确固定，更新后可能变化。")
        }
        if tool == .python, pythonInMise { issues.append("mise 仍声明了 Python；统一到 uv 时会撤销此全局声明，并保留安装文件。") }
        if configuredVersions.count == 1, let expectedExecutable {
            if let probe, probe.succeeded {
                let matches: Bool
                if tool == .rust {
                    matches = probe.version == configuredVersions[0] && Self.canonical(probe.path) == Self.canonical(expectedExecutable)
                } else if tool == .dotnet {
                    matches = probe.version == configuredVersions[0]
                } else {
                    matches = Self.canonical(probe.path) == Self.canonical(expectedExecutable)
                }
                if !matches { issues.append("登录 shell 的实际环境与默认配置不一致，请检查 PATH 或启动配置。") }
            } else { issues.append("登录 shell 尚不能运行此默认环境。") }
        } else if configuredVersions.count == 1 {
            issues.append("默认版本未安装，或无法确认其可执行文件。")
        }
        if tool == .rust, let selected = configuredVersions.first, let rustupDefault, selected != rustupDefault {
            issues.append("rustup 默认 \(rustupDefault) 与 mise 默认 \(selected) 不一致；统一时会同步两者。")
        }
    }

    public static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }
    public static func contains(_ path: String, in directory: String) -> Bool {
        let root = canonical(directory)
        return canonical(path).hasPrefix(root == "/" ? root : root + "/")
    }
}

public struct DevelopmentSnapshot: Codable, Sendable {
    public var date = Date()
    public var environments: [DevelopmentEnvironment] = []
    public var issues: [String] = []
    public var managers: [String: String] = [:]
    public var commandEnvironment: [String: String] = [:]
    public var pythonInMise = false
    public var uvBinDirectory: String?
    public var rustupDefault: String?
    public var platformSDKs: [DevelopmentInstallation] = []
    public var brewDependents: [String: [String]]? = nil
    public var attentionCount: Int { environments.filter { !$0.issues.isEmpty }.count }
    // Environment variables are only used in memory, never included in diagnostic exports.
    enum CodingKeys: String, CodingKey {
        case date, environments, issues, managers, pythonInMise, uvBinDirectory, rustupDefault, platformSDKs, brewDependents
    }
}

public struct DevelopmentCommand: Equatable, Sendable {
    public let executable: String
    public let arguments: [String]
    public var display: String { ([executable] + arguments).map(Self.quote).joined(separator: " ") }
    public static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

public struct DevelopmentPlan: Identifiable, Equatable, Sendable {
    public var id: String { tool.rawValue + ":" + version }
    public let tool: DevelopmentTool
    public let version: String
    public let commands: [DevelopmentCommand]
    public let previousDefaults: [String]
    public let previousRequests: [String]
    public let pythonInMise: Bool
    public let rustupDefault: String?
    public var remoteRelease: DevelopmentRelease? = nil
    public var terminalRepair: DevelopmentTerminalRepair? = nil
}

public struct DevelopmentError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum DevelopmentPlanner {
    public static func plan(tool: DevelopmentTool, version: String, snapshot: DevelopmentSnapshot) throws -> DevelopmentPlan {
        try makePlan(tool: tool, version: version, snapshot: snapshot, remoteRelease: nil)
    }

    public static func updatePlan(tool: DevelopmentTool, release: DevelopmentRelease, snapshot: DevelopmentSnapshot, report: DevelopmentUpdateReport) throws -> DevelopmentPlan {
        guard Date().timeIntervalSince(report.checkedAt) < 24 * 3600,
              let environment = snapshot.environments.first(where: { $0.tool == tool }),
              let updates = report.matches(environment), updates.issue == nil, updates.releases.contains(release),
              DevelopmentVersions.newer(release.version, than: updates.current, tool: tool) else {
            throw DevelopmentError("更新清单已过期、环境发生变化或目标不是新版本，请重新检测。")
        }
        return try makePlan(tool: tool, version: release.version, snapshot: snapshot, remoteRelease: release)
    }

    private static func makePlan(tool: DevelopmentTool, version: String, snapshot: DevelopmentSnapshot, remoteRelease: DevelopmentRelease?) throws -> DevelopmentPlan {
        guard snapshot.issues.isEmpty else { throw DevelopmentError("环境检测尚不完整，请解决检测提示后刷新。") }
        guard let environment = snapshot.environments.first(where: { $0.tool == tool }), environment.managed, !environment.externalDependency,
              (environment.selectableVersions.contains(version) || remoteRelease != nil),
              version.range(of: #"^[A-Za-z0-9][A-Za-z0-9._+-]{0,100}$"#, options: .regularExpression) != nil else {
            throw DevelopmentError("版本不在当前可管理清单中，请刷新后选择。")
        }
        var commands: [DevelopmentCommand] = []
        func manager(_ name: String) throws -> String {
            guard let path = snapshot.managers[name], path.hasPrefix("/") else { throw DevelopmentError("未找到 \(name)，请先安装并配置此管理工具。") }
            return path
        }
        if tool == .python {
            let uv = try manager("uv")
            commands.append(DevelopmentCommand(executable: uv, arguments: ["python", "install", "--default", "--force", version]))
            commands.append(DevelopmentCommand(executable: uv, arguments: ["python", "pin", "--global", "--managed-python", version]))
            if snapshot.pythonInMise {
                commands.append(DevelopmentCommand(executable: try manager("mise"), arguments: ["unuse", "--global", "--no-prune", "python"]))
            }
        } else {
            commands.append(DevelopmentCommand(executable: try manager("mise"), arguments: ["use", "--global", "--pin", tool.rawValue + "@" + version]))
            if tool == .rust {
                commands.append(DevelopmentCommand(executable: try manager("rustup"), arguments: ["default", version]))
            }
        }
        let terminalRepair = environment.hasRuntimeMismatch ? try DevelopmentTerminalRepair.prepare(snapshot: snapshot) : nil
        return DevelopmentPlan(tool: tool, version: version, commands: commands, previousDefaults: environment.configuredVersions,
                               previousRequests: environment.requestedVersions, pythonInMise: snapshot.pythonInMise, rustupDefault: snapshot.rustupDefault, remoteRelease: remoteRelease,
                               terminalRepair: terminalRepair)
    }
}
