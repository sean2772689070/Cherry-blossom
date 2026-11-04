import Foundation
import Testing
@testable import MiniCareCore

@Test func softwareMemoryExcludesSystemBundlesAndServices() throws {
    func group(_ path: String) -> ProcessGroup { ProcessGroup(name: "App", path: path, footprint: 1, count: 1, pids: [123]) }
    for path in ["/System/Library/CoreServices/Dock.app", "/System/Applications/Notes.app", "/usr/libexec/WindowServer", "/Applications/Safari.app", "pid:123"] {
        #expect(!group(path).isUserApplication, "\(path)")
    }
    #expect(group("/Applications/ChatGPT.app").isUserApplication)
    #expect(group("/fixture/home/Applications/Editor.app").isUserApplication)
    #expect(group("/Applications/Utilities/ThirdPartyTool.app").isUserApplication)
    let link = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".app")
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/System/Library/CoreServices/Dock.app")
    defer { try? FileManager.default.removeItem(at: link) }
    #expect(!group(link.path).isUserApplication)
}
