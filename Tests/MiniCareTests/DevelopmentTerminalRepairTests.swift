import Foundation
import Darwin
import Testing
@testable import MiniCareDevelopment

private final class TerminalFixture {
    let root: URL
    var file: URL { root.appendingPathComponent(".zshrc") }
    init() throws {
        let parent = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        root = parent.appendingPathComponent("CherryTerminal-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: root) }
    func write(_ text: String, at file: URL? = nil, executable: Bool = false) throws {
        let file = file ?? self.file
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: executable ? 0o700 : 0o600], ofItemAtPath: file.path)
    }
    var snapshot: DevelopmentSnapshot {
        DevelopmentSnapshot(managers: ["mise": root.appendingPathComponent("manager with space/mise").path], commandEnvironment: ["ZDOTDIR": root.path])
    }
    func prepare() throws -> DevelopmentTerminalRepair { try DevelopmentTerminalRepair.prepare(snapshot: snapshot, home: root) }
}

@Test func terminalRepairPreservesUserConfigurationAndIsIdempotent() throws {
    let original = "# user comment\nexport BUN_INSTALL=\"$HOME/.bun\"\nexport PATH=\"$BUN_INSTALL/bin:$PATH\"\n"
    let snippet = DevelopmentTerminalRepair.configuration(mise: "/fixture/mise", uvBin: "/fixture/uv bin")
    let once = try DevelopmentTerminalRepair.replacingBlock(in: original, snippet: snippet)
    let twice = try DevelopmentTerminalRepair.replacingBlock(in: once, snippet: snippet)
    #expect(once == twice)
    #expect(once.hasPrefix(original))
    let withLaterPATH = once + "export PATH=\"/fixture/later:$PATH\"\n"
    let moved = try DevelopmentTerminalRepair.replacingBlock(in: withLaterPATH, snippet: snippet)
    #expect(moved.hasSuffix(snippet + "\n"))
    #expect(moved.components(separatedBy: DevelopmentTerminalRepair.start).count == 2)
    #expect(moved.contains("export PATH=\"/fixture/later:$PATH\""))
}

@Test func actualZshResolvesManagedBunAfterStandalonePATHOverride() throws {
    let f = try TerminalFixture()
    let managed = f.root.appendingPathComponent("managed/bin"), standalone = f.root.appendingPathComponent("standalone/bin")
    try f.write("#!/bin/sh\nprintf '1.4.4\\n'\n", at: managed.appendingPathComponent("bun"), executable: true)
    try f.write("#!/bin/sh\nprintf '1.3.14\\n'\n", at: standalone.appendingPathComponent("bun"), executable: true)
    let fakeMise = f.root.appendingPathComponent("manager with space/mise")
    try f.write("#!/bin/sh\nprintf '%s\\n' " + DevelopmentCommand.quote("export PATH=" + DevelopmentCommand.quote(managed.path) + ":\"$PATH\"") + "\n", at: fakeMise, executable: true)
    let original = "# test startup\nexport PATH=" + DevelopmentCommand.quote(standalone.path) + ":\"$PATH\"\n"
    try f.write(original)
    let env = ["ZDOTDIR": f.root.path, "HOME": f.root.path, "PATH": "/usr/bin:/bin"]
    let command = DevelopmentCommand(executable: "/bin/zsh", arguments: ["-dlic", "command -v bun; bun --version"])
    let before = try DevelopmentCommandRunner.run(command, directory: f.root, environment: env)
    #expect(before.text.contains("1.3.14"))
    let repair = try f.prepare(), backup = try #require(try repair.apply())
    #expect(try String(contentsOfFile: backup, encoding: .utf8) == original)
    let attributes = try FileManager.default.attributesOfItem(atPath: backup)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    for flags in ["-dlic", "-dic"] {
        let after = try DevelopmentCommandRunner.run(DevelopmentCommand(executable: "/bin/zsh", arguments: [flags, "command -v bun; bun --version"]), directory: f.root, environment: env)
        #expect(after.status == 0)
        #expect(after.text.contains(managed.appendingPathComponent("bun").path))
        #expect(after.text.contains("1.4.4"))
        #expect(!after.text.contains("1.3.14"))
    }
    #expect(try f.prepare().apply() == nil)
}

@Test func staleTerminalRepairCannotOverwriteNewUserEdits() throws {
    let f = try TerminalFixture(); try f.write("# original\n")
    let repair = try f.prepare()
    try f.write("# edited while preview open\n")
    #expect(throws: DevelopmentError.self) { try repair.apply() }
    #expect(try String(contentsOf: f.file, encoding: .utf8) == "# edited while preview open\n")
}

@Test func invalidZshSyntaxIsRejectedBeforeWritingOrBackingUp() throws {
    let f = try TerminalFixture(); let text = "if then\n"
    try f.write(text)
    let repair = try f.prepare()
    #expect(throws: DevelopmentError.self) { try repair.apply() }
    #expect(try String(contentsOf: f.file, encoding: .utf8) == text)
    #expect(try FileManager.default.contentsOfDirectory(atPath: f.root.path) == [".zshrc"])
}

@Test func linkedAndMalformedStartupFilesCannotBeRewritten() throws {
    let f = try TerminalFixture(), target = f.root.appendingPathComponent("real.zshrc")
    try f.write("# keep\n", at: target)
    try FileManager.default.createSymbolicLink(at: f.file, withDestinationURL: target)
    #expect(throws: DevelopmentError.self) { try f.prepare() }
    #expect(try String(contentsOf: target, encoding: .utf8) == "# keep\n")
    #expect(throws: DevelopmentError.self) {
        try DevelopmentTerminalRepair.replacingBlock(in: DevelopmentTerminalRepair.start + "\n", snippet: "new")
    }
    #expect(throws: DevelopmentError.self) {
        try DevelopmentTerminalRepair.replacingBlock(in: DevelopmentTerminalRepair.end + "\n" + DevelopmentTerminalRepair.start, snippet: "new")
    }
}

@Test func missingStartupFileCanBeCreatedWithoutInventingAnOriginalBackup() throws {
    let f = try TerminalFixture()
    let repair = try f.prepare()
    #expect(try repair.apply() == nil)
    #expect(try String(contentsOf: f.file, encoding: .utf8).contains(DevelopmentTerminalRepair.start))
}

@Test func unifyingAMismatchedBunIncludesTerminalRepairInThePreviewedPlan() throws {
    let f = try TerminalFixture(); try f.write("export PATH=\"/fixture/old-bun:$PATH\"\n")
    var snapshot = f.snapshot
    snapshot.environments = [DevelopmentEnvironment(tool: .bun,
        installations: [DevelopmentInstallation(version: "1.4.4", path: "/fixture/mise/bun", source: "mise", selectable: true)],
        configuredVersions: ["1.4.4"], requestedVersions: ["1.4.4"],
        probe: DevelopmentProbe(path: "/fixture/old-bun/bun", versionOutput: "1.3.14", succeeded: true),
        expectedExecutable: "/fixture/mise/bun")]
    let plan = try DevelopmentPlanner.plan(tool: .bun, version: "1.4.4", snapshot: snapshot)
    #expect(plan.terminalRepair?.path == f.file.path)
    #expect(plan.terminalRepair?.snippet.contains("env -s zsh") == true)
    try f.write("# updated by user\n")
    let changed = try DevelopmentPlanner.plan(tool: .bun, version: "1.4.4", snapshot: snapshot)
    #expect(plan != changed)
}

@Test func queuedTerminalRepairContainsOnlyAFingerprintOfPrivateConfiguration() throws {
    let f = try TerminalFixture(); try f.write("# private-user-startup-content\n")
    let repair = try f.prepare(), request = DevelopmentJobRequest.terminal(repair)
    let encoded = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
    #expect(request.terminalFingerprint == repair.fingerprint)
    #expect(!encoded.contains("private-user-startup-content"))
    try f.write("# subsequent edit\n")
    #expect(try f.prepare().fingerprint != request.terminalFingerprint)
}
