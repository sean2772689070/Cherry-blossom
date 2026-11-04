import Foundation
import Darwin

struct DevelopmentCommandResult: Sendable {
    let status: Int32
    let output: Data
    let error: Data
    var text: String { String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
    func requireSuccess() throws -> Data {
        guard status == 0 else {
            let detail = String(decoding: error.isEmpty ? output : error, as: UTF8.self).suffix(3000)
            throw DevelopmentError("命令未完成（\(status)）：\(detail)")
        }
        return output
    }
}

enum DevelopmentCommandRunner {
    static func run(_ command: DevelopmentCommand, directory: URL, environment: [String: String], timeout: TimeInterval = 15,
                    outputLimit: Int = 4 * 1024 * 1024,
                    progress: (@Sendable (String) -> Void)? = nil) throws -> DevelopmentCommandResult {
        let process = Process(), stdout = Pipe(), stderr = Pipe()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments; process.currentDirectoryURL = directory; process.environment = environment
        process.standardOutput = stdout; process.standardError = stderr; process.standardInput = FileHandle.nullDevice
        try process.run()
        let handles = [stdout.fileHandleForReading, stderr.fileHandleForReading]
        let descriptors = handles.map(\.fileDescriptor)
        for fd in descriptors { _ = fcntl(fd, F_SETFL, O_NONBLOCK) }
        defer { for handle in handles { try? handle.close() } }
        var data = [Data(), Data()], ended = [false, false], buffer = [UInt8](repeating: 0, count: 16384)
        let deadline = ProcessInfo.processInfo.systemUptime + max(0.1, timeout)
        do {
            while !ended.allSatisfy({ $0 }) || process.isRunning {
                try Task.checkCancellation()
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw DevelopmentError("操作超时，已停止当前命令；请刷新核对已完成的步骤。") }
                var polls = descriptors.enumerated().map { pollfd(fd: ended[$0.offset] ? -1 : $0.element, events: Int16(POLLIN | POLLHUP), revents: 0) }
                _ = poll(&polls, nfds_t(polls.count), 50)
                for index in descriptors.indices where !ended[index] {
                    // Bound each drain so a noisy writer cannot starve timeout and cancellation checks.
                    for _ in 0..<32 {
                        let count = Darwin.read(descriptors[index], &buffer, buffer.count)
                        if count == 0 { ended[index] = true; break }
                        if count < 0 {
                            if errno == EINTR { continue }
                            if errno == EAGAIN { break }
                            throw DevelopmentError("无法读取管理工具的输出。")
                        }
                        if progress == nil {
                            guard data[0].count + data[1].count <= outputLimit - count else { throw DevelopmentError("管理工具输出超过限制，已停止当前命令。") }
                        }
                        data[index].append(contentsOf: buffer.prefix(count))
                        if progress != nil, data[index].count > max(1, outputLimit / 2) { data[index] = data[index].suffix(max(1, outputLimit / 2)) }
                        progress?(String(decoding: buffer.prefix(count), as: UTF8.self))
                    }
                }
            }
        } catch {
            if process.isRunning {
                process.terminate()
                let stop = ProcessInfo.processInfo.systemUptime + 0.5
                while process.isRunning && ProcessInfo.processInfo.systemUptime < stop { Thread.sleep(forTimeInterval: 0.01) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            process.waitUntilExit()
            throw error
        }
        process.waitUntilExit()
        return DevelopmentCommandResult(status: process.terminationStatus, output: data[0], error: data[1])
    }
}

struct DevelopmentShellSnapshot: Sendable {
    var probes: [String: DevelopmentProbe] = [:]
    var managers: [String: String] = [:]
    var environment: [String: String] = [:]

    static func parse(_ text: String) -> Self {
        var result = Self()
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            if fields.count == 5, fields[0] == "__CHERRY_RUNTIME__" {
                result.probes[fields[1]] = DevelopmentProbe(path: fields[2], versionOutput: fields[3], succeeded: fields[4] == "0")
            } else if fields.count == 3, fields[0] == "__CHERRY_MANAGER__", fields[2].hasPrefix("/") {
                result.managers[fields[1]] = fields[2]
            } else if fields.count == 3, fields[0] == "__CHERRY_ENV__" {
                result.environment[fields[1]] = fields[2]
            }
        }
        return result
    }

    static var script: String {
        var script = """
        for key in PATH ZDOTDIR XDG_CONFIG_HOME XDG_DATA_HOME MISE_DATA_DIR MISE_CONFIG_DIR MISE_GLOBAL_CONFIG_FILE UV_PYTHON_INSTALL_DIR UV_PYTHON_BIN_DIR CARGO_HOME RUSTUP_HOME JAVA_HOME DOTNET_ROOT ANDROID_HOME ANDROID_SDK_ROOT; do
          value=${(P)key}
          if [[ -n "$value" ]]; then printf '__CHERRY_ENV__\\t%s\\t%s\\n' "$key" "$value"; fi
        done
        for name in mise uv brew rustup; do
          resolved=$(whence -p "$name" 2>/dev/null) || resolved=''
          printf '__CHERRY_MANAGER__\\t%s\\t%s\\n' "$name" "$resolved"
        done
        developer_dir=$(/usr/bin/xcode-select -p 2>/dev/null) || developer_dir=''

        """
        for tool in DevelopmentTool.allCases {
            let command = ([tool.command] + tool.versionArguments).map(DevelopmentCommand.quote).joined(separator: " ")
            script += """
            resolved=$(whence -p \(DevelopmentCommand.quote(tool.command)) 2>/dev/null) || resolved=''
            raw=''; result=127
            if [[ -n "$resolved" && ! ( "$resolved" = /usr/bin/java && -z "$JAVA_HOME" ) && ! ( -z "$developer_dir" && ( "$resolved" = /usr/bin/swift || "$resolved" = /usr/bin/clang || "$resolved" = /usr/bin/python3 ) ) ]]; then
              if raw=$(command \(command) 2>&1); then result=0; else result=$?; fi
              raw=${raw%%$'\\n'*}; raw=${raw//$'\\t'/ }
            fi
            printf '__CHERRY_RUNTIME__\\t%s\\t%s\\t%s\\t%s\\n' '\(tool.rawValue)' "$resolved" "$raw" "$result"

            """
        }
        return script
    }
}

struct DevelopmentScanner {
    let home: URL
    var baseEnvironment: [String: String]

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.home = home
        baseEnvironment = environment
        // The app may inherit an old activated toolchain. Probe a fresh login shell instead.
        for key in Array(baseEnvironment.keys) where key.hasPrefix("__MISE") || key == "MISE_SHELL" ||
            (key.hasPrefix("MISE_") && key.hasSuffix("_VERSION")) || ["RUSTUP_TOOLCHAIN", "VIRTUAL_ENV", "CONDA_PREFIX", "JAVA_HOME", "DOTNET_ROOT"].contains(key) {
            baseEnvironment.removeValue(forKey: key)
        }
        baseEnvironment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        baseEnvironment["NO_COLOR"] = "1"
        baseEnvironment["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        baseEnvironment["MISE_NOT_FOUND_AUTO_INSTALL"] = "0"
    }

    func scan() throws -> DevelopmentSnapshot {
        let shellResult = try DevelopmentCommandRunner.run(DevelopmentCommand(executable: "/bin/zsh", arguments: ["-lic", DevelopmentShellSnapshot.script]),
                                                            directory: home, environment: baseEnvironment, timeout: 30)
        let shell = DevelopmentShellSnapshot.parse(String(decoding: try shellResult.requireSuccess(), as: UTF8.self))
        guard shell.probes.count == DevelopmentTool.allCases.count else { throw DevelopmentError("无法完整读取登录 shell，请检查 shell 启动配置后重试。") }
        var snapshot = DevelopmentSnapshot(managers: shell.managers)
        snapshot.commandEnvironment = baseEnvironment.merging(shell.environment) { _, new in new }
        // Global operations must not be overridden by a parent project's active environment.
        snapshot.commandEnvironment.removeValue(forKey: "RUSTUP_TOOLCHAIN")
        func run(_ name: String, _ args: [String]) throws -> DevelopmentCommandResult {
            guard let path = snapshot.managers[name] else { throw DevelopmentError("未找到 \(name)。") }
            return try DevelopmentCommandRunner.run(DevelopmentCommand(executable: path, arguments: args), directory: home, environment: snapshot.commandEnvironment)
        }
        var allMise: [String: [MiseDevelopmentVersion]] = [:], globalMise: [String: [MiseDevelopmentVersion]] = [:]
        if snapshot.managers["mise"] != nil {
            do {
                allMise = try JSONDecoder().decode([String: [MiseDevelopmentVersion]].self, from: run("mise", ["ls", "--json"]).requireSuccess())
                globalMise = try JSONDecoder().decode([String: [MiseDevelopmentVersion]].self, from: run("mise", ["ls", "--global", "--json"]).requireSuccess())
            } catch { snapshot.issues.append("mise 清单读取失败：\(error.localizedDescription)") }
        }
        snapshot.pythonInMise = !(globalMise["python"] ?? []).isEmpty
        var uvVersions: [UVDevelopmentVersion] = [], uvRoot: String?, uvPin: String?
        if snapshot.managers["uv"] != nil {
            do {
                uvVersions = try JSONDecoder().decode([UVDevelopmentVersion].self, from: run("uv", ["python", "list", "--only-installed", "--output-format", "json", "--offline"]).requireSuccess())
                let root = try run("uv", ["python", "dir"]), bin = try run("uv", ["python", "dir", "--bin"])
                _ = try root.requireSuccess(); _ = try bin.requireSuccess()
                guard root.text.hasPrefix("/"), bin.text.hasPrefix("/") else { throw DevelopmentError("uv 返回了无效的安装目录。") }
                uvRoot = root.text; snapshot.uvBinDirectory = bin.text
                let pin = try run("uv", ["python", "pin", "--global", "--offline"])
                if pin.status == 0, !pin.text.isEmpty { uvPin = pin.text }
                else if !String(decoding: pin.error, as: UTF8.self).contains("No Python version file found") {
                    _ = try pin.requireSuccess()
                }
            } catch { snapshot.issues.append("uv 清单读取失败：\(error.localizedDescription)") }
        }
        var rustVersions: [DevelopmentInstallation] = []
        if snapshot.managers["rustup"] != nil {
            do {
                let result = try run("rustup", ["toolchain", "list"])
                _ = try result.requireSuccess()
                let root = snapshot.commandEnvironment["RUSTUP_HOME"] ?? home.appendingPathComponent(".rustup").path
                let parsed = Self.rustInstallations(result.text, root: root)
                rustVersions = parsed.installations; snapshot.rustupDefault = parsed.defaultVersion
            } catch { snapshot.issues.append("rustup 清单读取失败：\(error.localizedDescription)") }
        }
        var brewVersions: [DevelopmentTool: [DevelopmentInstallation]] = [:]
        if snapshot.managers["brew"] != nil {
            do {
                let list = try run("brew", ["list", "--formula", "--versions"]), cellar = try run("brew", ["--cellar"])
                _ = try list.requireSuccess(); _ = try cellar.requireSuccess()
                guard cellar.text.hasPrefix("/") else { throw DevelopmentError("Homebrew 返回了无效的安装目录。") }
                let inventory = try run("brew", ["info", "--json=v2", "--installed"]).requireSuccess()
                let dependents = try DevelopmentBrewInventory.dependents(inventory)
                snapshot.brewDependents = dependents
                brewVersions = Self.brewInstallations(list.text, cellar: cellar.text, dependents: dependents)
            } catch { snapshot.issues.append("Homebrew 依赖副本清单读取失败：\(error.localizedDescription)") }
        }
        for tool in DevelopmentTool.allCases {
            let globals = globalMise[tool.rawValue] ?? [], versions = allMise[tool.rawValue] ?? []
            var entry = DevelopmentEnvironment(tool: tool, probe: shell.probes[tool.rawValue])
            entry.installations = versions.filter(\.installed).compactMap { record in
                record.installPath.map { DevelopmentInstallation(version: record.version, path: $0 + "/" + tool.executableRelativePath, source: "mise", selectable: tool.manager == .mise) }
            }
            entry.installations += brewVersions[tool] ?? []
            if tool == .rust { entry.installations = rustVersions.isEmpty ? entry.installations : rustVersions }
            if tool.manager == .mise {
                entry.configuredVersions = globals.map(\.version)
                entry.requestedVersions = globals.compactMap(\.requestedVersion)
                if let record = globals.first, record.installed, let root = record.installPath { entry.expectedExecutable = root + "/" + tool.executableRelativePath }
                if tool == .rust, globals.first?.installed == true { entry.expectedExecutable = snapshot.managers["rustup"] }
            } else if tool == .python {
                if let uvRoot {
                    entry.installations += uvVersions.compactMap { record in
                        guard let reportedPath = record.path, !reportedPath.isEmpty else { return nil }
                        // uv emits paths relative to its working directory in JSON as well as text.
                        let path = Self.resolvePath(reportedPath, relativeTo: home)
                        let owned = DevelopmentEnvironment.contains(path, in: uvRoot)
                        let physical = DevelopmentEnvironment.canonical(path)
                        let source = owned ? "uv" : physical.hasPrefix("/opt/homebrew/Cellar/") || physical.hasPrefix("/usr/local/Cellar/") ? "Homebrew" : path == "/usr/bin/python3" ? "系统" : "其他"
                        return DevelopmentInstallation(version: record.version, path: DevelopmentEnvironment.canonical(path), source: source,
                                                       selectable: owned && record.implementation == "cpython" && (record.variant == nil || record.variant == "default"))
                    }
                }
                entry.configuredVersions = uvPin.map { [$0] } ?? []
                entry.requestedVersions = entry.configuredVersions
                entry.expectedExecutable = entry.installations.first { $0.source == "uv" && $0.version == uvPin }?.path
                // Offer migration of the current CPython version without changing the user's minor version implicitly.
                if let current = entry.probe?.version, Self.isPythonVersion(current),
                   !entry.installations.contains(where: { $0.selectable && $0.version == current }) {
                    entry.installations.append(DevelopmentInstallation(version: current, path: entry.probe?.path ?? "", source: "可移交 uv", selectable: true))
                }
            } else if let probe = entry.probe, probe.succeeded {
                entry.configuredVersions = [probe.version ?? probe.versionOutput]
            }
            if let probe = entry.probe, probe.succeeded, !probe.path.isEmpty,
               !entry.installations.contains(where: { DevelopmentEnvironment.canonical($0.path) == DevelopmentEnvironment.canonical(probe.path) }) {
                entry.installations.append(DevelopmentInstallation(version: probe.version ?? probe.versionOutput, path: probe.path,
                                                                   source: tool.manager == .xcode ? "Xcode" : tool.manager == .system ? "系统" : "当前入口", selectable: false))
            }
            entry.installations = Self.deduplicate(entry.installations)
            entry.evaluate(pythonInMise: snapshot.pythonInMise, rustupDefault: snapshot.rustupDefault)
            snapshot.environments.append(entry)
        }
        let android = snapshot.commandEnvironment["ANDROID_HOME"] ?? snapshot.commandEnvironment["ANDROID_SDK_ROOT"] ?? home.appendingPathComponent("Library/Android/sdk").path
        if FileManager.default.fileExists(atPath: android) {
            let platforms = (try? FileManager.default.contentsOfDirectory(atPath: android + "/platforms"))?.filter { $0.hasPrefix("android-") }.sorted() ?? []
            snapshot.platformSDKs = [DevelopmentInstallation(version: platforms.isEmpty ? "已安装" : platforms.joined(separator: "、"), path: android, source: "Android SDK", selectable: false)]
        }
        return snapshot
    }

    static func isPythonVersion(_ version: String) -> Bool {
        version.range(of: #"^3\.\d+\.\d+$"#, options: .regularExpression) != nil
    }

    static func resolvePath(_ path: String, relativeTo home: URL) -> String {
        if path == "~" { return home.path }
        if path.hasPrefix("~/") { return home.appendingPathComponent(String(path.dropFirst(2))).standardizedFileURL.path }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path).standardizedFileURL.path }
        return home.appendingPathComponent(path).standardizedFileURL.path
    }

    static func rustInstallations(_ text: String, root: String) -> (installations: [DevelopmentInstallation], defaultVersion: String?) {
        var installations: [DevelopmentInstallation] = [], defaultVersion: String?
        for line in text.split(separator: "\n") {
            guard let name = line.split(separator: " ").first else { continue }
            let match = name.range(of: #"^\d+\.\d+\.\d+(?=-(?:aarch64|x86_64)-)"#, options: .regularExpression)
            let version = match.map { String(name[$0]) } ?? String(name)
            installations.append(DevelopmentInstallation(version: version, path: root + "/toolchains/" + String(name) + "/bin/rustc", source: "mise / rustup", selectable: match != nil))
            if line.dropFirst(name.count).contains("default") { defaultVersion = version }
        }
        return (installations, defaultVersion)
    }

    static func deduplicate(_ installations: [DevelopmentInstallation]) -> [DevelopmentInstallation] {
        var result: [DevelopmentInstallation] = [], indices: [String: Int] = [:]
        for installation in installations {
            let key = DevelopmentEnvironment.canonical(installation.path) + ":" + installation.version
            if let index = indices[key] {
                if installation.selectable && !result[index].selectable { result[index] = installation }
            } else { indices[key] = result.count; result.append(installation) }
        }
        return result
    }

    static func brewInstallations(_ text: String, cellar: String, dependents: [String: [String]] = [:]) -> [DevelopmentTool: [DevelopmentInstallation]] {
        var result: [DevelopmentTool: [DevelopmentInstallation]] = [:]
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: " ").map(String.init)
            guard let name = fields.first else { continue }
            let tool: DevelopmentTool
            switch name {
            case "go": tool = .go
            case "ruby": tool = .ruby
            case "kotlin": tool = .kotlin
            case "llvm": tool = .clang
            default:
                if name == "openjdk" || name.hasPrefix("openjdk@") { tool = .java }
                else if name.hasPrefix("python@") { tool = .python }
                else { continue }
            }
            for version in fields.dropFirst() {
                let plain = String(version.split(separator: "_").first ?? Substring(version))
                let suffix: String
                if tool == .java { suffix = "/libexec/openjdk.jdk/Contents/Home/bin/java" }
                else if tool == .python { suffix = "/bin/python" + plain.split(separator: ".").prefix(2).joined(separator: ".") }
                else { suffix = "/bin/" + tool.command }
                let path = cellar + "/" + name + "/" + version + suffix
                let required = !(dependents[name] ?? []).isEmpty
                result[tool, default: []].append(DevelopmentInstallation(version: plain, path: path,
                    source: required ? "Homebrew · 依赖保留" : "Homebrew · 独立安装",
                    selectable: !required && (tool == .ruby || tool == .kotlin || tool == .go)))
            }
        }
        return result
    }
}

public actor DevelopmentEnvironmentService {
    public static let shared = DevelopmentEnvironmentService()
    public func scan() throws -> DevelopmentSnapshot { try DevelopmentScanner().scan() }

    public func apply(_ plan: DevelopmentPlan, progress: @escaping @Sendable (String) -> Void = { _ in }) throws -> DevelopmentSnapshot {
        let scanner = DevelopmentScanner(), current = try scanner.scan()
        let fresh: DevelopmentPlan
        if let release = plan.remoteRelease {
            guard let report = DevelopmentUpdateStorage.load() else { throw DevelopmentError("更新清单已失效，请重新检测。") }
            fresh = try DevelopmentPlanner.updatePlan(tool: plan.tool, release: release, snapshot: current, report: report)
        } else { fresh = try DevelopmentPlanner.plan(tool: plan.tool, version: plan.version, snapshot: current) }
        guard plan == fresh else { throw DevelopmentError("默认配置或工具路径已变化，请刷新并重新预览操作。") }
        if plan.tool == .rust, let repair = try RustInstallLayout.prepare(home: scanner.home, environment: current.commandEnvironment) {
            progress(repair + "\n")
        }
        try Self.execute(plan, run: { command in
            progress("执行：" + command.display + "\n")
            return try DevelopmentCommandRunner.run(command, directory: scanner.home, environment: current.commandEnvironment,
                timeout: 900, outputLimit: 256 * 1024, progress: progress)
        })
        if let repair = plan.terminalRepair {
            do { _ = try repair.apply() }
            catch { throw DevelopmentError("版本设置已完成，但终端入口修复失败，请刷新核对：\(error.localizedDescription)") }
        }
        let updated = try scanner.scan()
        DevelopmentUpdateStorage.reconcile(updated)
        return updated
    }

    public func repairTerminal(_ plan: DevelopmentTerminalRepair) throws -> DevelopmentSnapshot {
        let scanner = DevelopmentScanner(), current = try scanner.scan()
        guard try DevelopmentTerminalRepair.prepare(snapshot: current) == plan else { throw DevelopmentError("终端配置或管理工具已变化，请重新预览。") }
        _ = try plan.apply()
        return try scanner.scan()
    }

    static func execute(_ plan: DevelopmentPlan, run: (DevelopmentCommand) throws -> DevelopmentCommandResult) throws {
        var completed = 0
        for command in plan.commands {
            do { _ = try run(command).requireSuccess(); completed += 1 }
            catch {
                throw DevelopmentError("已完成 \(completed)/\(plan.commands.count) 步，后续步骤已停止。已完成的设置不会自动回滚，请刷新核对。\n\(error.localizedDescription)")
            }
        }
    }
}
