import Foundation
import Testing
import CNativeSensors
@testable import MiniCareCore

@Test func topKMatchesFullSortWithBoundedStorage() {
    var heap = BoundedTopK<Int>(limit: 100, preferred: >)
    var values: [Int] = []
    for i in 0..<10000 { let value = (i * 7919) % 104729; values.append(value); heap.insert(value); #expect(heap.count <= 100) }
    #expect(heap.sorted() == Array(values.sorted(by: >).prefix(100)))
    var empty = BoundedTopK<Int>(limit: 0, preferred: >); empty.insert(1); #expect(empty.count == 0)
}
@Test func processRecordsDoNotReserveLongPathsPerSlot() {
    #expect(MemoryLayout<MCProcessSample>.stride <= 40)
    #expect(MemoryLayout<MCProcessSample>.stride * 256 < 16384)
}
@Test func subprocessOutputAndDeadlineAreBounded() {
    let start = ProcessInfo.processInfo.systemUptime
    #expect(SystemCommand.data("/bin/sh", ["-c", "trap '' TERM; sleep 10"], timeout: 0.15) == nil)
    #expect(ProcessInfo.processInfo.systemUptime - start < 1.5)
    #expect(SystemCommand.data("/usr/bin/yes", ["fixture"], timeout: 1, outputLimit: 8192) == nil)
    #expect(SystemCommand.data("/bin/echo", ["fixture"]) == Data("fixture\n".utf8))
}
@Test func slowVolumeTopologyDoesNotBlockFastSampling() async throws {
    let sensors = Sensors(volumeLoader: {
        Thread.sleep(forTimeInterval: 0.35)
        return [VolumeInfo(name: "fixture", path: "/fixture", total: 100, free: 40, external: false, physicalDisk: "disk0", connection: "fixture", smart: "Not Supported")]
    })
    let start = ProcessInfo.processInfo.systemUptime
    _ = await sensors.snapshot()
    let immediate = await sensors.snapshot()
    #expect(ProcessInfo.processInfo.systemUptime - start < 0.3)
    #expect(immediate.volumes.isEmpty)
    try await Task.sleep(for: .milliseconds(500))
    #expect(await sensors.snapshot().volumes.first?.name == "fixture")
}
@Test func configurationRejectsOversizeAndRecoversLastGood() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("settings.json")
    try ConfigurationFile.write(JSONEncoder().encode(FanPreferences()), to: file)
    try Data("invalid json".utf8).write(to: file)
    let result = ConfigurationFile.load(FanPreferences.self, at: file)
    #expect(result.value != nil && result.issue != nil)
    try Data(repeating: 1, count: 1024).write(to: file)
    #expect(throws: (any Error).self) { try ConfigurationFile.read(file, limit: 100) }
}

@Test func monitorLayoutMigrationBoundsWidthAndPreservesPriority() throws {
    let legacy = try JSONDecoder().decode(MonitorSettings.self, from: Data("{\"order\":[\"fan\",\"cpu\",\"fan\"],\"maximumWidth\":999999}".utf8))
    #expect(legacy.order.prefix(2) == [.fan, .cpu])
    #expect(Set(legacy.order).count == StatusMetric.allCases.count)
    #expect(legacy.maximumWidth == 800)
    let compact = try JSONDecoder().decode(MonitorSettings.self, from: Data("{\"compact\":true,\"maximumWidth\":-20}".utf8))
    #expect(compact.compact && compact.maximumWidth == 120)
}

@Test func snapshotsDecodeAcrossProtocolAdditionsWithoutInventedReadings() throws {
    var snapshot = MachineSnapshot()
    snapshot.networkReady = false
    snapshot.metricIssues = ["cpu": "baseline", "network": "baseline"]
    let encoded = try JSONEncoder().encode(snapshot)
    let decoded = try JSONDecoder().decode(MachineSnapshot.self, from: encoded)
    #expect(decoded.networkReady == false && decoded.issue(for: "cpu") == "baseline")
    #expect(decoded.temperature == nil && decoded.controlTemperature == nil)
    var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    object.removeValue(forKey: "networkReady"); object.removeValue(forKey: "metricIssues")
    let legacy = try JSONDecoder().decode(MachineSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(legacy.networkReady == nil && legacy.metricIssues == nil)
}

private final class WalkCapture {
    var files: [String] = []
    var errors = 0
    var stopAfter = Int.max
}
private func captureWalk(_ root: URL, capture: WalkCapture) -> Int32 {
    root.path.withCString { path in
        mc_walk_files(path, { entry, context in
            guard let entry, let context else { return false }
            let capture = Unmanaged<WalkCapture>.fromOpaque(context).takeUnretainedValue()
            if entry.pointee.error != 0 { capture.errors += 1 }
            if entry.pointee.regular != 0, let path = entry.pointee.path { capture.files.append(String(cString: path)) }
            return capture.files.count < capture.stopAfter
        }, Unmanaged.passUnretained(capture).toOpaque())
    }
}
@Test func nativeWalkDoesNotFollowLinksAndStopsOnCallbackCancellation() throws {
    let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root.appendingPathComponent("nested"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    for index in 0..<40 { try Data([1, 2]).write(to: root.appendingPathComponent("nested/\(index)")) }
    try fm.createSymbolicLink(at: root.appendingPathComponent("escape"), withDestinationURL: fm.homeDirectoryForCurrentUser)
    let full = WalkCapture()
    #expect(captureWalk(root, capture: full) == 0)
    #expect(full.files.count == 40 && full.errors == 0)
    #expect(full.files.allSatisfy { $0.hasPrefix(root.path + "/nested/") })
    let partial = WalkCapture(); partial.stopAfter = 3
    #expect(captureWalk(root, capture: partial) == 1)
    #expect(partial.files.count == 3)
    #expect(captureWalk(root.appendingPathComponent("escape"), capture: WalkCapture()) == -1)
}

@Test func fanlessHardwareDoesNotReopenSMCOnEveryRetryInterval() {
    var opens = 0, time = 0.0
    let sensors = HardwareSensors(open: { opens += 1; return 1 }, close: { _ in }, read: { _, key in
        if key == "FNum" { return 0 }
        return key == "Tp0b" ? 45 : nil
    }, clock: { time })
    for index in 0..<100 { time = Double(index * 60); _ = sensors.values() }
    #expect(opens == 1)
    #expect(sensors.fanCount == 0)
    sensors.reset(); _ = sensors.values()
    #expect(opens == 2)
}

@Test func missingPrimaryConfigurationUsesSharedLastGoodBackup() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("settings.json")
    var settings = MonitorSettings(); settings.interval = 5
    try ConfigurationFile.write(JSONEncoder().encode(settings), to: file)
    try FileManager.default.removeItem(at: file)
    let recovered = ConfigurationFile.load(MonitorSettings.self, at: file)
    #expect(recovered.value?.interval == 5)
    #expect(recovered.issue != nil)
}
