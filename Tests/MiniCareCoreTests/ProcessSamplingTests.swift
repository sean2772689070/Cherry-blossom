import Foundation
import Testing
import CNativeSensors
@testable import MiniCareCore

private final class ProcessFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [MCProcessSample]
    private var time: Double = 1
    private var lookups = 0
    init(count: Int) {
        records = (0..<count).map { index in
            var value = MCProcessSample()
            value.pid = Int32(index + 1); value.started = 1; value.footprint = 1024; value.cpu_seconds = 1
            return value
        }
    }
    var identityReads: Int { lock.withLock { lookups } }
    func clock() -> Double { lock.withLock { time } }
    func read(_ buffer: inout [MCProcessSample], _ unreadable: inout Int32, _ total: inout Int32) -> Int32 {
        lock.withLock {
            for index in 0..<min(buffer.count, records.count) { buffer[index] = records[index] }
            unreadable = 0; total = Int32(records.count)
            return Int32(records.count)
        }
    }
    func identity(_ pid: Int32) -> (String, String) {
        lock.withLock {
            lookups += 1
            return ("Helper", "/Applications/Fixture.app/Contents/MacOS/Helper")
        }
    }
    func advance(reuseFirstPID: Bool = false) {
        lock.withLock {
            time += 2
            for index in records.indices { records[index].cpu_seconds += 0.5 }
            if reuseFirstPID { records[0].started = 2; records[0].cpu_seconds = 0.1 }
        }
    }
}

@Test func processSamplingCachesIdentityAndAggregatesManyHelpers() async throws {
    let fixture = ProcessFixture(count: 700)
    let sampler = ProcessSampler(readSamples: { fixture.read(&$0, &$1, &$2) }, readIdentity: { fixture.identity($0) }, clock: { fixture.clock() })
    let initial = await sampler.sample()
    let initialGroup = try #require(initial.applications.first)
    #expect(initial.readable == 700 && !initial.truncated)
    #expect(initialGroup.footprint == 700 * 1024 && initialGroup.pids.count == 700 && initialGroup.count == 700)
    #expect(initialGroup.cpu == nil)
    fixture.advance()
    let next = await sampler.sample()
    #expect(fixture.identityReads == 700)
    #expect(abs((try #require(next.groups.first?.cpu)) - 700 * 25) < 0.0001)
    fixture.advance(reuseFirstPID: true)
    let reused = await sampler.sample()
    #expect(fixture.identityReads == 701)
    #expect(abs((try #require(reused.groups.first?.cpu)) - 699 * 25) < 0.0001)
    await sampler.reset()
    let reset = await sampler.sample()
    #expect(reset.groups.first?.cpu == nil)
    #expect(fixture.identityReads == 1401)
}

@Test func processClassificationIsPartOfSnapshotAndRechecksNewIdentity() throws {
    let link = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".app")
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/Applications/Fixture.app")
    defer { try? FileManager.default.removeItem(at: link) }
    let sampled = ProcessGroup(name: "Fixture", path: link.path, footprint: 1, count: 1, pids: [1])
    #expect(sampled.isUserApplication)
    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/System/Library/CoreServices/Dock.app")
    #expect(sampled.isUserApplication)
    #expect(!ProcessGroup(name: "Fixture", path: link.path, footprint: 1, count: 1, pids: [1]).isUserApplication)
}
