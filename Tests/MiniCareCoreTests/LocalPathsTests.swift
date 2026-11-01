import Foundation
import Testing
@testable import MiniCareCore

@Test func migrationRequiresAnExplicitNarrowRoot() throws {
    let missing = try JSONDecoder().decode(LocalPaths.self, from: Data("{}".utf8))
    #expect(missing.migrationURL(for: "Library/Caches/example") == nil)
    #expect(missing.externalVolumeURL == nil)
    for path in ["", "relative/path", "/", "/Volumes", "/Users", "/System", "/Library", "/Applications", "/Volumes/Fixture/../Other", FileManager.default.homeDirectoryForCurrentUser.path] {
        let data = try JSONSerialization.data(withJSONObject: ["storageMigrationPath": path])
        let config = try JSONDecoder().decode(LocalPaths.self, from: data)
        #expect(config.migrationURL(for: "Library/Caches/example") == nil)
    }
}

@Test func migrationPreservesExactRelativePathAndRejectsEscapes() throws {
    let config = try JSONDecoder().decode(LocalPaths.self, from: Data(#"{"storageMigrationPath":"/Volumes/Fixture/Migration/data"}"#.utf8))
    #expect(config.migrationURL(for: "Library/Caches/example")?.path == "/Volumes/Fixture/Migration/data/Library/Caches/example")
    for path in ["", "/Library/Caches", "../Documents", "Library/../Documents", "Library/./Caches"] {
        #expect(config.migrationURL(for: path) == nil)
    }
}
