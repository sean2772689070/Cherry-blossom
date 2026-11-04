import Foundation
import Testing
@testable import MiniCareDevelopment

@Test func rustMigrationPutsTemporaryDirectoryOnToolchainVolumeAndIsIdempotent() throws {
    let fm = FileManager.default
    let fixture = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: fixture) }
    let root = fixture.appendingPathComponent(".rustup")
    let external = fixture.appendingPathComponent("external")
    try fm.createDirectory(at: root.appendingPathComponent("tmp"), withIntermediateDirectories: true)
    try fm.createDirectory(at: external.appendingPathComponent("toolchains"), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: root.appendingPathComponent("toolchains"), withDestinationURL: external.appendingPathComponent("toolchains"))
    let volume: (URL) throws -> UInt64 = { $0.resolvingSymlinksInPath().path.hasPrefix(external.path) ? 2 : 1 }
    #expect(try RustInstallLayout.prepare(home: fixture, environment: [:], device: volume) != nil)
    #expect(try fm.destinationOfSymbolicLink(atPath: root.appendingPathComponent("tmp").path) == external.appendingPathComponent(".cherry-rustup-tmp").path)
    #expect(try RustInstallLayout.prepare(home: fixture, environment: [:], device: volume) == nil)
}

@Test func rustMigrationPreservesInProgressExtractionAndCustomRustupHome() throws {
    let fm = FileManager.default
    let fixture = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: fixture) }
    let root = fixture.appendingPathComponent("custom"), external = fixture.appendingPathComponent("external")
    try fm.createDirectory(at: root.appendingPathComponent("tmp"), withIntermediateDirectories: true)
    try fm.createDirectory(at: external.appendingPathComponent("toolchains"), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: root.appendingPathComponent("toolchains"), withDestinationURL: external.appendingPathComponent("toolchains"))
    let file = root.appendingPathComponent("tmp/active-component")
    try Data("keep".utf8).write(to: file)
    let volume: (URL) throws -> UInt64 = { $0.resolvingSymlinksInPath().path.hasPrefix(external.path) ? 2 : 1 }
    #expect(throws: DevelopmentError.self) {
        try RustInstallLayout.prepare(home: fixture, environment: ["RUSTUP_HOME": root.path], device: volume)
    }
    #expect(try String(contentsOf: file, encoding: .utf8) == "keep")
    try fm.removeItem(at: file)
    #expect(try RustInstallLayout.prepare(home: fixture, environment: ["RUSTUP_HOME": root.path], device: volume) != nil)
    #expect(!fm.fileExists(atPath: fixture.appendingPathComponent(".rustup").path))
}
