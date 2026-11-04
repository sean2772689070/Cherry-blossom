import CryptoKit
import Foundation
import Testing
@testable import MiniCare

private func withDigestFixture(_ body: (URL) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("CherryDigest-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    try body(root)
}

@Test func sampledDigestIsCompleteAcrossSmallFileBoundaries() throws {
    try withDigestFixture { root in
        for size in [0, 1, 65_535, 65_536, 65_537, 131_071, 131_072] {
            let data = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            let url = root.appendingPathComponent("\(size).bin")
            try data.write(to: url)
            let file = AnalysisFile(url: url, identity: try #require(FileIdentity(url)))
            let expected = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            #expect(try FileAnalysis.digest(file, partial: true) == expected)
            #expect(try FileAnalysis.digest(file) == expected)
        }
    }
}

@Test func duplicateScanStillVerifiesUnsampledMiddleAndCollapsesHardLinks() throws {
    try withDigestFixture { root in
        let data = Data(repeating: 65, count: 131_073)
        let a = root.appendingPathComponent("a.bin")
        try data.write(to: a)
        try data.write(to: root.appendingPathComponent("b.bin"))
        try FileManager.default.linkItem(at: a, to: root.appendingPathComponent("hardlink.bin"))
        var different = data
        different[65_536] = 66 // outside both 64 KiB sample ranges
        try different.write(to: root.appendingPathComponent("different-middle.bin"))
        let result = try FileAnalysis.duplicates(root, progress: ScanProgress())
        #expect(result.groups.count == 1)
        #expect(result.groups.first?.files.count == 2)
        #expect(result.groups.first?.files.contains { $0.name == "different-middle.bin" } == false)
        #expect(result.skipped == 0)
    }
}

@Test func duplicateScanReusesCompleteSmallSamplesWithoutMergingDifferentContent() throws {
    try withDigestFixture { root in
        for size in [1, 65_536, 65_537, 131_072] {
            let data = Data(repeating: 65, count: size)
            for suffix in ["a", "b"] {
                try data.write(to: root.appendingPathComponent("\(size)-\(suffix).bin"))
            }
            try Data(repeating: 66, count: size).write(to: root.appendingPathComponent("\(size)-unique.bin"))
        }
        let result = try FileAnalysis.duplicates(root, progress: ScanProgress())
        #expect(result.groups.count == 4)
        #expect(result.groups.allSatisfy { $0.files.count == 2 })
        #expect(result.skipped == 0)
    }
}
