@testable import MiniCareDevelopment
import Foundation
import Testing
@testable import MiniCare

private func developmentSnapshot(_ tool: DevelopmentTool, version: String = "1.97.0") -> DevelopmentSnapshot {
    let installation = DevelopmentInstallation(version: version, path: "/fixture/runtime/bin/" + tool.command, source: tool.manager.rawValue, selectable: true)
    let entry = DevelopmentEnvironment(tool: tool, installations: [installation], configuredVersions: [version], requestedVersions: [version])
    return DevelopmentSnapshot(environments: [entry], managers: ["mise": "/fixture/mise", "uv": "/fixture/uv", "rustup": "/fixture/rustup"])
}

@Test func installedRustVersionsDoNotCreateMultipleActiveEnvironments() {
    var entry = developmentSnapshot(.rust).environments[0]
    entry.installations.append(DevelopmentInstallation(version: "1.95.0", path: "/fixture/old/bin/rustc", source: "mise / rustup", selectable: true))
    entry.probe = DevelopmentProbe(path: "/fixture/cargo/bin/rustc", versionOutput: "rustc 1.97.0 (fixture)", succeeded: true)
    entry.expectedExecutable = "/fixture/cargo/bin/rustc"
    entry.evaluate(rustupDefault: "1.97.0")
    #expect(entry.issues.isEmpty)
    #expect(entry.configuredVersions == ["1.97.0"])
    entry.evaluate(rustupDefault: "1.95.0")
    #expect(entry.issues.contains { $0.contains("rustup 默认") })
}

@Test func runtimeOverridesAndMultipleConfiguredVersionsAreDistinguished() {
    var entry = developmentSnapshot(.bun, version: "1.4.0").environments[0]
    entry.expectedExecutable = "/fixture/mise/bun/bin/bun"
    entry.probe = DevelopmentProbe(path: "/fixture/standalone/bun", versionOutput: "1.3.14", succeeded: true)
    entry.evaluate()
    #expect(entry.issues.contains { $0.contains("实际环境与默认配置不一致") })
    #expect(!entry.issues.contains { $0.contains("启用了多个") })
    entry.issues = []; entry.configuredVersions = ["1.4.0", "1.3.14"]
    entry.evaluate()
    #expect(entry.issues.contains { $0.contains("启用了多个") })
}

@Test func fuzzyGlobalRequestsNeedAnExactPin() {
    var entry = developmentSnapshot(.rust).environments[0]
    entry.requestedVersions = ["latest"]
    entry.expectedExecutable = "/fixture/rustc"
    entry.probe = DevelopmentProbe(path: "/fixture/rustc", versionOutput: "rustc 1.97.0", succeeded: true)
    entry.evaluate()
    #expect(entry.issues.count == 1)
    #expect(entry.issues[0].contains("精确固定"))
}

@Test func pythonMigrationPreparesUVBeforeRemovingMiseAndNeverPrunes() throws {
    var snapshot = developmentSnapshot(.python, version: "3.14.4")
    snapshot.pythonInMise = true
    let plan = try DevelopmentPlanner.plan(tool: .python, version: "3.14.4", snapshot: snapshot)
    #expect(plan.commands.map(\.executable) == ["/fixture/uv", "/fixture/uv", "/fixture/mise"])
    #expect(plan.commands[0].arguments == ["python", "install", "--default", "--force", "3.14.4"])
    #expect(plan.commands[1].arguments == ["python", "pin", "--global", "--managed-python", "3.14.4"])
    #expect(plan.commands[2].arguments == ["unuse", "--global", "--no-prune", "python"])
    #expect(!plan.commands.contains { $0.arguments.contains("uninstall") })
}

@Test func rustPlanPinsMiseAndAlignsRustupWithoutRemovingOtherToolchains() throws {
    let plan = try DevelopmentPlanner.plan(tool: .rust, version: "1.97.0", snapshot: developmentSnapshot(.rust))
    #expect(plan.commands.map(\.arguments) == [["use", "--global", "--pin", "rust@1.97.0"], ["default", "1.97.0"]])
}

@Test func incompleteInventoryAndUnlistedVersionsCannotAuthorizeCommands() throws {
    var snapshot = developmentSnapshot(.rust)
    #expect(throws: DevelopmentError.self) { try DevelopmentPlanner.plan(tool: .rust, version: "1.95.0", snapshot: snapshot) }
    #expect(throws: DevelopmentError.self) { try DevelopmentPlanner.plan(tool: .rust, version: "1.97.0;touch /fixture/unwanted", snapshot: snapshot) }
    snapshot.issues = ["unreadable configuration"]
    #expect(throws: DevelopmentError.self) { try DevelopmentPlanner.plan(tool: .rust, version: "1.97.0", snapshot: snapshot) }
    snapshot.issues = []; snapshot.managers.removeValue(forKey: "rustup")
    #expect(throws: DevelopmentError.self) { try DevelopmentPlanner.plan(tool: .rust, version: "1.97.0", snapshot: snapshot) }
}

@Test func failedPythonSetupNeverWithdrawsMiseConfiguration() throws {
    var snapshot = developmentSnapshot(.python, version: "3.13.13")
    snapshot.pythonInMise = true
    let plan = try DevelopmentPlanner.plan(tool: .python, version: "3.13.13", snapshot: snapshot)
    var executed: [DevelopmentCommand] = []
    #expect(throws: DevelopmentError.self) {
        try DevelopmentEnvironmentService.execute(plan) { command in
            executed.append(command)
            return DevelopmentCommandResult(status: executed.count == 2 ? 1 : 0, output: Data(), error: Data("fixture failure".utf8))
        }
    }
    #expect(executed.count == 2)
    #expect(!executed.contains { $0.executable == "/fixture/mise" })
}

@Test func changedDefaultsInvalidateAnAlreadyPreviewedPlan() throws {
    var snapshot = developmentSnapshot(.rust)
    let before = try DevelopmentPlanner.plan(tool: .rust, version: "1.97.0", snapshot: snapshot)
    snapshot.environments[0].requestedVersions = ["latest"]
    let after = try DevelopmentPlanner.plan(tool: .rust, version: "1.97.0", snapshot: snapshot)
    #expect(before != after)
}

@Test func uvOwnershipUsesDirectoryBoundariesAndAliasesDoNotLoseMigrationChoice() {
    #expect(DevelopmentEnvironment.contains("/fixture/uv/python/bin/python3", in: "/fixture/uv"))
    #expect(!DevelopmentEnvironment.contains("/fixture/uv-other/python3", in: "/fixture/uv"))
    let one = DevelopmentInstallation(version: "3.14.4", path: "/fixture/python/bin/python3", source: "mise", selectable: false)
    let migration = DevelopmentInstallation(version: "3.14.4", path: one.path, source: "可移交 uv", selectable: true)
    let result = DevelopmentScanner.deduplicate([one, migration])
    #expect(result.count == 1)
    #expect(result[0].selectable)
    #expect(result[0].source == "可移交 uv")
}

@Test func startupNoiseAndMissingCommandsDoNotCorruptShellProbe() {
    let text = """
    user startup output
    __CHERRY_MANAGER__\tmise\t/fixture/bin/mise
    __CHERRY_MANAGER__\tuv\t
    __CHERRY_RUNTIME__\trust\t/fixture/cargo/bin/rustc\trustc 1.97.0\t0
    __CHERRY_RUNTIME__\tbun\t\t\t127
    __CHERRY_ENV__\tPATH\t/fixture/bin:/usr/bin
    """
    let result = DevelopmentShellSnapshot.parse(text)
    #expect(result.managers["mise"] == "/fixture/bin/mise")
    #expect(result.managers["uv"] == nil)
    #expect(result.probes["rust"]?.version == "1.97.0")
    #expect(result.probes["bun"]?.succeeded == false)
    #expect(result.environment["PATH"] == "/fixture/bin:/usr/bin")
}

@Test func generatedDevelopmentProbeIsValidZsh() throws {
    let result = try DevelopmentCommandRunner.run(DevelopmentCommand(executable: "/bin/zsh", arguments: ["-n", "-c", DevelopmentShellSnapshot.script]),
                                                   directory: FileManager.default.temporaryDirectory, environment: [:])
    #expect(result.status == 0, "\(String(decoding: result.error, as: UTF8.self))")
}

@Test func uvRelativeJSONPathsAreResolvedAgainstCommandDirectory() {
    let home = URL(fileURLWithPath: "/fixture/home")
    #expect(DevelopmentScanner.resolvePath(".local/share/uv/python/3.13/bin/python3", relativeTo: home) == "/fixture/home/.local/share/uv/python/3.13/bin/python3")
    #expect(DevelopmentScanner.resolvePath("~/.local/bin/python3", relativeTo: home) == "/fixture/home/.local/bin/python3")
    #expect(DevelopmentScanner.resolvePath("/fixture/other/python3", relativeTo: home) == "/fixture/other/python3")
}

@Test func rustupCombinedDefaultMarkerAndSwiftDriverVersionAreParsedCorrectly() {
    let parsed = DevelopmentScanner.rustInstallations("1.95.0-aarch64-apple-darwin (active, default)\n1.97.0-aarch64-apple-darwin\nnightly-aarch64-apple-darwin\n", root: "/fixture/rustup")
    #expect(parsed.defaultVersion == "1.95.0")
    #expect(parsed.installations.filter(\.selectable).map(\.version) == ["1.95.0", "1.97.0"])
    let channel = DevelopmentScanner.rustInstallations("stable-aarch64-apple-darwin (default)", root: "/fixture/rustup")
    #expect(channel.defaultVersion == "stable-aarch64-apple-darwin")
    #expect(channel.installations[0].selectable == false)
    let swift = DevelopmentProbe(path: "/usr/bin/swift", versionOutput: "swift-driver version: 1.168.6 Apple Swift version 6.4.2 (swiftlang-fixture)", succeeded: true)
    #expect(swift.version == "6.4.2")
}

@Test func diagnosticExportOmitsInheritedEnvironmentAndSecrets() throws {
    var snapshot = developmentSnapshot(.python, version: "3.13.13")
    snapshot.commandEnvironment = ["PRIVATE_SENTINEL": "do-not-export", "PATH": "/fixture/bin"]
    let data = try JSONEncoder().encode(snapshot)
    let text = String(decoding: data, as: UTF8.self)
    #expect(!text.contains("PRIVATE_SENTINEL"))
    #expect(!text.contains("do-not-export"))
    #expect(try JSONDecoder().decode(DevelopmentSnapshot.self, from: data).commandEnvironment.isEmpty)
}

@Test func brewDependencyVersionsAreInventoryWithoutUninstallActions() {
    let entries = DevelopmentScanner.brewInstallations("openjdk@21 21.0.13\nruby 4.0.8\ngo 1.26.5\n", cellar: "/fixture/Cellar", dependents: ["openjdk@21": ["kotlin-language-server"]])
    #expect(entries[.java]?.first?.selectable == false)
    #expect(entries[.java]?.first?.path.contains("openjdk.jdk/Contents/Home/bin/java") == true)
    #expect(entries[.ruby]?.first?.selectable == true)
}

@Test func commandRunnerSeparatesErrorsAndBoundsHungOrNoisyTools() throws {
    let directory = FileManager.default.temporaryDirectory
    let command = DevelopmentCommand(executable: "/bin/sh", arguments: ["-c", "printf 'ok'; printf 'detail' >&2; exit 7"])
    let result = try DevelopmentCommandRunner.run(command, directory: directory, environment: [:])
    #expect(result.status == 7)
    #expect(result.text == "ok")
    #expect(String(decoding: result.error, as: UTF8.self) == "detail")
    #expect(throws: DevelopmentError.self) {
        try DevelopmentCommandRunner.run(DevelopmentCommand(executable: "/bin/sh", arguments: ["-c", "exec /bin/sleep 5"]), directory: directory, environment: [:], timeout: 0.1)
    }
    #expect(throws: DevelopmentError.self) {
        try DevelopmentCommandRunner.run(DevelopmentCommand(executable: "/usr/bin/printf", arguments: ["123456789"]), directory: directory, environment: [:], outputLimit: 4)
    }
}
