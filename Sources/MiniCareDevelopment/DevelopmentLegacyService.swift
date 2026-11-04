import Foundation
import Darwin
import MiniCareSupport

public struct DevelopmentLegacyCandidate: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let path: String
    public let detail: String
    public let ready: Bool
}

enum DevelopmentLegacyIdentity: Equatable {
    case file(UInt64, UInt64, Int64, Int, Int)
    static func read(_ path: String) -> Self? {
        var s = stat()
        guard lstat(path, &s) == 0, s.st_uid == getuid(), [S_IFREG, S_IFLNK].contains(s.st_mode & S_IFMT) else { return nil }
        return .file(UInt64(s.st_dev), UInt64(s.st_ino), s.st_size, s.st_ctimespec.tv_sec, s.st_ctimespec.tv_nsec)
    }
}

public enum DevelopmentLegacyService {
    private static var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    static func replacementReady(_ tool: DevelopmentTool, _ snapshot: DevelopmentSnapshot) -> Bool {
        guard snapshot.issues.isEmpty, let entry = snapshot.environments.first(where: { $0.tool == tool }),
              entry.configuredVersions.count == 1, entry.probe?.succeeded == true,
              entry.expectedExecutable != nil, !entry.hasRuntimeMismatch, entry.issues.isEmpty else { return false }
        if tool == .python { return !snapshot.pythonInMise }
        return entry.tool.manager == .mise
    }

    public static func candidates(snapshot: DevelopmentSnapshot) -> [DevelopmentLegacyCandidate] {
        var result: [DevelopmentLegacyCandidate] = []
        for name in ["bun", "bunx"] {
            let path = home.appendingPathComponent(".bun/bin/" + name).path
            if DevelopmentLegacyIdentity.read(path) != nil {
                result.append(DevelopmentLegacyCandidate(id: "standalone-" + name, title: "独立安装的 " + name, path: path,
                    detail: "核对 mise Bun 后将旧入口移到废纸篓；保留 .bun 中的全局包、pi 命令和补全配置。", ready: replacementReady(.bun, snapshot)))
            }
        }
        let nodeLink = "/usr/local/bin/node"
        if let link = try? FileManager.default.destinationOfSymbolicLink(atPath: nodeLink), link.contains("/mise/installs/node/") {
            let writable = DevelopmentLegacyIdentity.read(nodeLink) != nil && FileManager.default.isWritableFile(atPath: "/usr/local/bin")
            result.append(DevelopmentLegacyCandidate(id: "stale-node-alias", title: "固定旧版本的 Node 入口", path: nodeLink,
                detail: writable ? "将旧符号链接替换为 mise shim，使新版本和项目版本能自动生效。" : "此链接由管理员拥有，指向 mise 已管理的旧版本；当前终端使用受管新版本。保留该受保护入口，不作为独立运行时删除。",
                ready: writable && replacementReady(.node, snapshot)))
        }
        if let uses = snapshot.brewDependents?["kotlin"], uses.isEmpty,
           snapshot.environments.first(where: { $0.tool == .kotlin })?.installations.contains(where: { $0.source.hasPrefix("Homebrew") }) == true {
            result.append(DevelopmentLegacyCandidate(id: "brew-kotlin", title: "Homebrew 独立 Kotlin", path: "Homebrew / kotlin",
                detail: "确认无其他 Homebrew 包依赖、mise Kotlin 可用后，使用 brew uninstall kotlin 移除；不回收它的依赖。", ready: replacementReady(.kotlin, snapshot)))
        }
        if let old = snapshot.environments.first(where: { $0.tool == .python })?.installations.first(where: { $0.source == "mise" }) {
            result.append(DevelopmentLegacyCandidate(id: "mise-python-" + old.version, title: "旧 mise Python " + old.version, path: old.path,
                detail: "先检查项目引用，将旧全局包迁移到 uv 创建的独立兼容环境并核对依赖，再通过 mise 卸载旧解释器。", ready: replacementReady(.python, snapshot)))
        }
        return result
    }

    static func remove(id: String, snapshot: DevelopmentSnapshot, progress: @escaping @Sendable (String) -> Void) throws -> String {
        guard let candidate = candidates(snapshot: snapshot).first(where: { $0.id == id }), candidate.ready else {
            throw DevelopmentError("旧安装已变化，或替代环境尚未通过复检；未移除任何文件。")
        }
        let env = snapshot.commandEnvironment.merging(["HOMEBREW_NO_AUTOREMOVE": "1", "HOMEBREW_NO_INSTALL_CLEANUP": "1"]) { _, new in new }
        func run(_ command: DevelopmentCommand, timeout: TimeInterval = 60) throws -> DevelopmentCommandResult {
            progress(command.display)
            let result = try DevelopmentCommandRunner.run(command, directory: home, environment: env, timeout: timeout,
                outputLimit: 256 * 1024, progress: progress)
            _ = try result.requireSuccess(); return result
        }
        if id == "brew-kotlin" {
            guard let brew = snapshot.managers["brew"] else { throw DevelopmentError("未找到 Homebrew。") }
            let uses = try run(DevelopmentCommand(executable: brew, arguments: ["uses", "--installed", "kotlin"]))
            guard uses.text.isEmpty else { throw DevelopmentError("Kotlin 已被其他 Homebrew 包依赖，已保留：" + uses.text) }
            _ = try run(DevelopmentCommand(executable: brew, arguments: ["uninstall", "--formula", "kotlin"]))
            return "已通过 Homebrew 移除独立 Kotlin；mise 环境和 Homebrew 依赖保持可用。"
        }
        if id.hasPrefix("mise-python-") {
            guard let mise = snapshot.managers["mise"], let uv = snapshot.managers["uv"],
                  let python = snapshot.environments.first(where: { $0.tool == .python }), let target = python.expectedExecutable,
                  let targetVersion = python.configuredVersions.first else { throw DevelopmentError("uv Python 默认环境不完整。") }
            let oldVersion = String(id.dropFirst("mise-python-".count))
            guard oldVersion.split(separator: ".").prefix(2) == targetVersion.split(separator: ".").prefix(2) else {
                throw DevelopmentError("旧 Python 与 uv 默认环境的小版本不同，需要先迁移项目和全局依赖，已保留旧解释器。")
            }
            progress("正在检查项目对旧 Python 的引用")
            try requireNoPythonReferences(oldVersion: oldVersion, interpreter: target)
            let packagesData = try run(DevelopmentCommand(executable: candidate.path, arguments: ["-m", "pip", "list", "--format=json"])).output
            let packages = try packagePins(packagesData)
            let recordRoot = home.appendingPathComponent("Library/Application Support/MiniCare/DevelopmentMigration")
            try FileManager.default.createDirectory(at: recordRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let record = recordRoot.appendingPathComponent("python-" + oldVersion + "-" + UUID().uuidString + ".json")
            try packagesData.write(to: record, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: record.path)
            if !packages.isEmpty {
                // uv's base interpreter is externally managed. Preserve old global dependencies in an isolated uv venv.
                let compatibility = home.appendingPathComponent("Library/Application Support/MiniCare/DevelopmentEnvironments/legacy-python-" + oldVersion)
                let interpreter = compatibility.appendingPathComponent("bin/python")
                if !FileManager.default.fileExists(atPath: compatibility.path) {
                    _ = try run(DevelopmentCommand(executable: uv, arguments: ["venv", "--python", target, "--no-python-downloads", compatibility.path]))
                }
                guard compatibility.path == compatibility.resolvingSymlinksInPath().path,
                      FileManager.default.isExecutableFile(atPath: interpreter.path) else { throw DevelopmentError("兼容虚拟环境路径无效，已保留旧解释器。") }
                _ = try run(DevelopmentCommand(executable: uv, arguments: ["pip", "install", "--python", interpreter.path] + packages), timeout: 600)
                _ = try run(DevelopmentCommand(executable: uv, arguments: ["pip", "check", "--python", interpreter.path]))
                let migrated = try run(DevelopmentCommand(executable: uv, arguments: ["pip", "list", "--python", interpreter.path, "--format=json"])).output
                let actual = Set(try packagePins(migrated))
                guard Set(packages).isSubset(of: actual) else { throw DevelopmentError("兼容环境包版本未完全匹配，已保留旧解释器。") }
                let oldBin = URL(fileURLWithPath: candidate.path).deletingLastPathComponent()
                let newBin = compatibility.appendingPathComponent("bin")
                let exposed = home.appendingPathComponent(".local/bin")
                for name in ["idna", "python-zig"] where FileManager.default.isExecutableFile(atPath: oldBin.appendingPathComponent(name).path) {
                    let source = newBin.appendingPathComponent(name), destination = exposed.appendingPathComponent(name)
                    guard FileManager.default.isExecutableFile(atPath: source.path) else { throw DevelopmentError("旧命令 \(name) 尚未迁移，已保留旧解释器。") }
                    if FileManager.default.fileExists(atPath: destination.path) {
                        guard destination.resolvingSymlinksInPath() == source else { throw DevelopmentError("\(name) 命令入口存在冲突，已保留旧解释器。") }
                    } else { try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: source) }
                }
            }
            _ = try run(DevelopmentCommand(executable: mise, arguments: ["uninstall", "python@" + oldVersion]), timeout: 180)
            return "已检查项目引用并迁移全局依赖，旧 mise Python 已卸载；Python 由 uv 管理。"
        }
        let path = candidate.path, source = URL(fileURLWithPath: path)
        guard source.deletingLastPathComponent().path == source.deletingLastPathComponent().resolvingSymlinksInPath().path,
              let identity = DevelopmentLegacyIdentity.read(path) else { throw DevelopmentError("旧入口不是可确认的用户文件。") }
        if id == "stale-node-alias" {
            guard let mise = snapshot.managers["mise"] else { throw DevelopmentError("未找到 mise。") }
            _ = try run(DevelopmentCommand(executable: mise, arguments: ["reshim"]))
            let dataRoot = env["MISE_DATA_DIR"] ?? home.appendingPathComponent(".local/share/mise").path
            let shim = URL(fileURLWithPath: dataRoot).appendingPathComponent("shims/node")
            guard FileManager.default.isExecutableFile(atPath: shim.path), DevelopmentLegacyIdentity.read(path) == identity else { throw DevelopmentError("mise shim 不可用或旧入口已变化。") }
            let original = try FileManager.default.destinationOfSymbolicLink(atPath: path)
            var trash: NSURL?
            try FileManager.default.trashItem(at: source, resultingItemURL: &trash)
            do {
                try FileManager.default.createSymbolicLink(at: source, withDestinationURL: shim)
                _ = try run(DevelopmentCommand(executable: path, arguments: ["--version"]))
            } catch {
                if (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) == shim.path { try? FileManager.default.removeItem(atPath: path) }
                if !FileManager.default.fileExists(atPath: path) { try? FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: original) }
                throw error
            }
            return "旧 Node 入口已移到废纸篓，并改为跟随 mise 的 shim。"
        }
        guard ["standalone-bun", "standalone-bunx"].contains(id), DevelopmentLegacyIdentity.read(path) == identity else { throw DevelopmentError("旧运行时目标无效或已变化。") }
        var trash: NSURL?
        try FileManager.default.trashItem(at: source, resultingItemURL: &trash)
        return "旧 \(source.lastPathComponent) 已移到废纸篓，全局包与命令数据已保留。"
    }

    static func packagePins(_ data: Data) throws -> [String] {
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: String]] else { throw DevelopmentError("旧 Python 包清单无法读取。") }
        return try rows.compactMap { row in
            guard let name = row["name"], let version = row["version"] else { throw DevelopmentError("旧 Python 包清单缺少字段。") }
            if ["pip", "setuptools", "wheel"].contains(name.lowercased()) { return nil }
            guard name.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil,
                  version.range(of: #"^[A-Za-z0-9][A-Za-z0-9.!+_-]*$"#, options: .regularExpression) != nil else { throw DevelopmentError("旧 Python 存在无法自动迁移的包版本。") }
            return name + "==" + version
        }.sorted()
    }

    static func requireNoPythonReferences(oldVersion: String, interpreter: String) throws {
        var roots = [home.appendingPathComponent("code"), home.appendingPathComponent("Projects"), home.appendingPathComponent("Developer")]
        let config = home.appendingPathComponent("Library/Application Support/MiniCare/local-paths.json")
        if let data = try? ConfigurationFile.read(config), let values = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let path = values["externalCodePath"] as? String { roots.append(URL(fileURLWithPath: path)) }
        let existing = roots.filter { FileManager.default.fileExists(atPath: $0.path) }.map(\.path)
        let command = DevelopmentCommand(executable: interpreter, arguments: ["-I", "-S", "-c", pythonReferenceScript, oldVersion] + existing)
        let result = try DevelopmentCommandRunner.run(command, directory: home, environment: ["PATH": "/usr/bin:/bin"], timeout: 65, outputLimit: 128 * 1024)
        _ = try result.requireSuccess()
        guard let value = try JSONSerialization.jsonObject(with: result.output) as? [String: Any],
              let references = value["references"] as? [String], let errors = value["errors"] as? [String] else {
            throw DevelopmentError("项目引用检查未返回完整结果，已保留旧 Python。")
        }
        guard references.isEmpty else { throw DevelopmentError("项目仍引用旧 Python，已保留：" + references.prefix(5).joined(separator: "\n")) }
        guard errors.isEmpty else { throw DevelopmentError("部分项目无法完成引用检查，已保留旧 Python：" + errors.prefix(3).joined(separator: "\n")) }
    }

    static let pythonReferenceScript = #"""
    import os, sys, json, time
    version, roots = sys.argv[1], sys.argv[2:]
    minor = '.'.join(version.split('.')[:2])
    references, errors = [], []
    excluded = {'node_modules', '.git', '.build', 'target', 'vendor', '.cache', '__pycache__', 'DerivedData'}
    deadline = time.monotonic() + 55
    count = 0
    def check(path):
        try:
            if os.path.islink(path):
                errors.append(path + ': linked config'); return
            with open(path, 'rb') as source:
                data = source.read(1048577)
            if len(data) > 1048576:
                errors.append(path + ': oversized config'); return
            text = data.decode('utf-8')
            if '/mise/installs/python/' in text and any(s in text for s in (version, '/latest', '/' + minor + '/')):
                references.append(path)
        except (OSError, UnicodeError) as error:
            errors.append(path + ': ' + type(error).__name__)
    for root in roots:
        for directory, folders, files in os.walk(root, topdown=True, followlinks=False, onerror=lambda e: errors.append(str(e))):
            count += len(folders) + len(files)
            if count > 3000000 or time.monotonic() > deadline or len(errors) > 100 or len(references) > 100:
                errors.append('scan limit'); break
            folders[:] = [name for name in folders if name not in excluded and not os.path.islink(os.path.join(directory, name))]
            if 'pyvenv.cfg' in files:
                check(os.path.join(directory, 'pyvenv.cfg'))
                folders[:] = []
    print(json.dumps({'references': references, 'errors': errors}))
    """#
}
