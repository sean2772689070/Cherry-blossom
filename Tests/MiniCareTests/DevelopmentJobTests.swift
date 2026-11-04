import Foundation
import Testing
@testable import MiniCareDevelopment

private final class QueueFixture {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("CherryQueue-" + UUID().uuidString)
    var store: DevelopmentJobStore { DevelopmentJobStore(directory: root) }
    deinit { try? FileManager.default.removeItem(at: root) }
}
private actor QueueExecutionProbe {
    var requests: [DevelopmentJobRequest] = []
    func append(_ request: DevelopmentJobRequest) { requests.append(request) }
}

@Test func queuePersistsAcrossReadersAndDeduplicatesActiveLanguageTargets() throws {
    let f = QueueFixture()
    let request = DevelopmentJobRequest(kind: .language, tool: .node, version: "26.13.0")
    let first = try f.store.enqueue([request, request, .terminal()])
    #expect(first.count == 2)
    #expect(try f.store.enqueue([request]).isEmpty)
    let reopened = DevelopmentJobStore(directory: f.root)
    #expect(try reopened.load().map(\.request) == [request, .terminal()])
    #expect(try reopened.load().allSatisfy { $0.status == .queued })
    let attributes = try FileManager.default.attributesOfItem(atPath: f.store.queueURL.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
}

@Test func failedQueueTaskDoesNotBlockFollowingTask() async throws {
    let f = QueueFixture(), probe = QueueExecutionProbe()
    try f.store.enqueue([.legacy("fixture"), .terminal()])
    try await DevelopmentJobWorker.run(store: f.store) { request, progress in
        await probe.append(request)
        progress.report("phase\n", phase: true)
        if request.kind == .legacy { throw DevelopmentError("fixture failure") }
        return "verified"
    }
    let jobs = try f.store.load()
    #expect(jobs.map(\.status) == [.failed, .succeeded])
    #expect(jobs[0].message == "fixture failure")
    #expect(jobs[1].message == "verified")
    #expect(await probe.requests.count == 2)
}

@Test func concurrentWorkersCannotRunTheSameTaskTwice() async throws {
    let f = QueueFixture(), probe = QueueExecutionProbe()
    let store = f.store
    try f.store.enqueue([.terminal()])
    try await withThrowingTaskGroup(of: Void.self) { group in
        for _ in 0..<2 {
            group.addTask {
                try await DevelopmentJobWorker.run(store: store) { request, _ in
                    await probe.append(request)
                    try await Task.sleep(for: .milliseconds(80))
                    return "done"
                }
            }
        }
        try await group.waitForAll()
    }
    #expect(await probe.requests.count == 1)
    #expect(try f.store.load().first?.status == .succeeded)
}

@Test func interruptedTaskRequiresExplicitRetryAndQueuedWorkCanContinue() async throws {
    let f = QueueFixture()
    let jobs = try f.store.enqueue([.legacy("interrupted"), .terminal()])
    try f.store.update(jobs[0].id) { $0.status = .running }
    try await DevelopmentJobWorker.run(store: f.store) { _, _ in "done" }
    let after = try f.store.load()
    #expect(after[0].status == .interrupted)
    #expect(after[1].status == .succeeded)
    #expect(try f.store.enqueue([jobs[0].request]).count == 1)
}

@Test func cancellingQueuedTaskNeverStartsItAndRunningTaskCannotBeCancelled() async throws {
    let f = QueueFixture(), probe = QueueExecutionProbe()
    let jobs = try f.store.enqueue([.terminal(), .legacy("fixture")])
    try f.store.cancel(jobs[0].id)
    try f.store.update(jobs[1].id) { $0.status = .running }
    #expect(throws: DevelopmentError.self) { try f.store.cancel(jobs[1].id) }
    try f.store.update(jobs[1].id) { $0.status = .queued }
    try await DevelopmentJobWorker.run(store: f.store) { request, _ in await probe.append(request); return "done" }
    #expect(try f.store.load().map(\.status) == [.cancelled, .succeeded])
    #expect(await probe.requests.count == 1)
}

@Test func progressAndHistoryHaveBoundedStorageAndClearingKeepsActiveWork() throws {
    let f = QueueFixture()
    let jobs = try f.store.enqueue([.terminal()])
    let progress = DevelopmentJobProgress(store: f.store, id: jobs[0].id)
    progress.report(String(repeating: "x", count: 30_000), phase: true)
    #expect(try f.store.load()[0].output.count == 6000)
    try f.store.clearFinished()
    #expect(try f.store.load().count == 1)
    try f.store.update(jobs[0].id) { $0.status = .succeeded }
    try f.store.clearFinished()
    #expect(try f.store.load().isEmpty)
}

@Test func corruptQueueIsPreservedInsteadOfBeingOverwrittenByNewWork() throws {
    let f = QueueFixture()
    try FileManager.default.createDirectory(at: f.root, withIntermediateDirectories: true)
    let invalid = Data("broken record".utf8)
    try invalid.write(to: f.store.queueURL)
    #expect(throws: DevelopmentError.self) { try f.store.enqueue([.terminal()]) }
    #expect(try Data(contentsOf: f.store.queueURL) == invalid)
}

@Test func streamedCommandRetainsBoundedTailWithoutFailingOnVerboseOutput() throws {
    let result = try DevelopmentCommandRunner.run(DevelopmentCommand(executable: "/bin/sh", arguments: ["-c", "i=0; while [ $i -lt 1000 ]; do printf 'output-line\n'; i=$((i+1)); done"]),
        directory: FileManager.default.temporaryDirectory, environment: [:], outputLimit: 100, progress: { _ in })
    #expect(result.status == 0)
    #expect(result.output.count <= 50)
}

@Test func managerUpgradesRespectHomebrewAndStandaloneOwnership() throws {
    let path = "/opt/homebrew/Cellar/mise/2026.7.7/bin/mise"
    let item = DevelopmentManagerUpdate(name: "mise", current: "2026.7.7", latest: "2026.10.20", executable: path, source: "Homebrew")
    let snapshot = DevelopmentSnapshot(managers: ["mise": path, "brew": "/fixture/brew"])
    let commands = try DevelopmentManagerUpdates.commands(item, snapshot: snapshot)
    #expect(commands.map(\.arguments) == [["update"], ["upgrade", "--formula", "mise"]])
    #expect(commands.allSatisfy { $0.executable == "/fixture/brew" })
    let uvPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/uv-fixture").path
    let uv = DevelopmentManagerUpdate(name: "uv", current: "0.11.29", latest: "0.13.6", executable: uvPath, source: "独立安装")
    let uvCommands = try DevelopmentManagerUpdates.commands(uv, snapshot: DevelopmentSnapshot(managers: ["uv": uvPath]))
    #expect(uvCommands[0].arguments == ["self", "update", "0.13.6"])
}

@Test func brewDependencyGraphIncludesInstalledRuntimeAndDeclaredDependencies() throws {
    let data = Data("""
    {"formulae":[
      {"name":"ruby","dependencies":[],"installed":[]},
      {"name":"cocoapods","dependencies":["ruby"],"installed":[]},
      {"name":"python@3.14","dependencies":[],"installed":[]},
      {"name":"mono","dependencies":[],"installed":[{"runtime_dependencies":[{"full_name":"python@3.14"}]}]},
      {"name":"kotlin","dependencies":[],"installed":[]}
    ],"casks":[{"token":"fixture-app","depends_on":{"formula":["ruby"]}}]}
    """.utf8)
    let graph = try DevelopmentBrewInventory.dependents(data)
    #expect(graph["ruby"] == ["cask:fixture-app", "cocoapods"])
    #expect(graph["python@3.14"] == ["mono"])
    #expect(graph["kotlin"] == [])
    var ruby = DevelopmentEnvironment(tool: .ruby, installations: [.init(version: "4.0.8", path: "/fixture/ruby", source: "Homebrew · 依赖保留", selectable: false)],
                                      probe: .init(path: "/fixture/ruby", versionOutput: "ruby 4.0.8", succeeded: true))
    ruby.evaluate()
    #expect(ruby.externalDependency)
    #expect(ruby.issues.isEmpty)
}

@Test func kotlinUsesItsActualKotlincLayoutAndDotnetUsesTheSDKRoot() {
    #expect(DevelopmentTool.kotlin.executableRelativePath == "kotlinc/bin/kotlin")
    #expect(DevelopmentTool.dotnet.executableRelativePath == "dotnet")
}

@Test func pythonMigrationPinsAreValidatedAndExcludePackagingBootstrapTools() throws {
    let data = Data("[{\"name\":\"pip\",\"version\":\"26.0.1\"},{\"name\":\"aiohttp\",\"version\":\"3.14.0\"}]".utf8)
    #expect(try DevelopmentLegacyService.packagePins(data) == ["aiohttp==3.14.0"])
    #expect(throws: DevelopmentError.self) { try DevelopmentLegacyService.packagePins(Data("[{\"name\":\"unsafe;command\",\"version\":\"1.0\"}]".utf8)) }
    #expect(!DevelopmentLegacyService.replacementReady(.bun, DevelopmentSnapshot()))
}

@Test func updateCacheIsInvalidatedWhenANewLanguageIsUnified() {
    let node = DevelopmentEnvironment(tool: .node, configuredVersions: ["26.13.0"])
    let snapshot = DevelopmentSnapshot(environments: [node])
    let report = DevelopmentUpdateReport(tools: [DevelopmentToolUpdates(tool: .node, current: "26.13.0")])
    #expect(DevelopmentUpdateService.sameToolset(report, snapshot: snapshot))
    var expanded = snapshot
    expanded.environments.append(DevelopmentEnvironment(tool: .kotlin, configuredVersions: ["2.4.20"]))
    #expect(!DevelopmentUpdateService.sameToolset(report, snapshot: expanded))
    var updatedManager = report; updatedManager.catalogNeedsRefresh = true
    #expect(updatedManager.cacheDuration == 0)
}

@Test func pythonReferenceScannerDetectsOldVenvAndSkipsDependencyTrees() throws {
    let f = QueueFixture()
    try FileManager.default.createDirectory(at: f.root.appendingPathComponent("project/.venv"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: f.root.appendingPathComponent("project/node_modules/ignored"), withIntermediateDirectories: true)
    let old = Data("home = /fixture/.local/share/mise/installs/python/3.14.4/bin\n".utf8)
    try old.write(to: f.root.appendingPathComponent("project/.venv/pyvenv.cfg"))
    try old.write(to: f.root.appendingPathComponent("project/node_modules/ignored/pyvenv.cfg"))
    guard let python = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/python3").path, "/usr/bin/python3"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }
    let command = DevelopmentCommand(executable: python, arguments: ["-I", "-S", "-c", DevelopmentLegacyService.pythonReferenceScript, "3.14.4", f.root.path])
    let result = try DevelopmentCommandRunner.run(command, directory: f.root, environment: ["PATH": "/usr/bin:/bin"])
    _ = try result.requireSuccess()
    let json = try #require(try JSONSerialization.jsonObject(with: result.output) as? [String: [String]])
    #expect(json["references"]?.count == 1)
    #expect(json["references"]?.first?.hasSuffix("project/.venv/pyvenv.cfg") == true)
    #expect(json["errors"] == [])
}

@Test func requestsAddedWhileWorkerIsRunningAreDrainedBeforeItExits() async throws {
    let f = QueueFixture(), store = f.store, probe = QueueExecutionProbe()
    try store.enqueue([.terminal()])
    try await DevelopmentJobWorker.run(store: store) { request, _ in
        await probe.append(request)
        if request.kind == .terminal { try store.enqueue([.legacy("next")]) }
        return "done"
    }
    #expect(await probe.requests.count == 2)
    #expect(try store.load().allSatisfy { $0.status == .succeeded })
}
