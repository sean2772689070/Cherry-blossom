import Foundation
import Darwin
import CoreGraphics
import ImageIO
import Testing
import MiniCareCore
@testable import MiniCare
@testable import CherryToolsCore

private final class Fixture {
    let root: URL
    init() throws {
        let pointer = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        let physical = URL(fileURLWithPath: String(cString: pointer)); free(pointer)
        root = physical.appendingPathComponent("CherryRegression-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    deinit { try? FileManager.default.removeItem(at: root) }
    func file(_ name: String, _ data: Data = Data("fixture".utf8)) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: url)
        return url
    }
    func app(_ name: String, id: String, helper: String) throws -> InstalledApp {
        let url = root.appendingPathComponent(name + ".app")
        _ = try file(name + ".app/Contents/Info.plist", PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id, "CFBundleName": name], format: .xml, options: 0))
        _ = try file(name + ".app/Contents/Helpers/Shared.app/Contents/Info.plist", PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": helper], format: .xml, options: 0))
        return InstalledApp(name: name, bundleID: id, version: "1", url: url)
    }
    func receipt() throws -> RemovalReceipt {
        let a = try file("trash/a"), b = try file("trash/b")
        return RemovalReceipt(id: UUID(), date: Date(), title: "fixture", appID: nil, files: [
            TrashedEntry(originalPath: root.appendingPathComponent("a").path, trashPath: a.path, identity: try #require(MaintenanceIdentity(a)), kind: .file, agentLabel: nil),
            TrashedEntry(originalPath: root.appendingPathComponent("b").path, trashPath: b.path, identity: try #require(MaintenanceIdentity(b)), kind: .file, agentLabel: nil)
        ], failures: [], remaining: [], notes: [], state: .completed)
    }
    func validate(_ entry: TrashedEntry) throws -> (URL, URL) {
        let source = URL(fileURLWithPath: try #require(entry.trashPath)), target = URL(fileURLWithPath: entry.originalPath)
        guard MaintenanceIdentity(source) == entry.identity, MaintenanceIdentity(target) == nil else { throw AnalysisError("conflict") }
        return (source, target)
    }
}

@Test func incompleteInventoryCannotAuthorizeRemoval() throws {
    #expect(throws: AnalysisError.self) { try ApplicationInventory(issues: [MaintenanceIssue(path: "/unavailable", message: "offline")]).requireComplete() }
    #expect(throws: AnalysisError.self) { try ApplicationInventory(cancelled: true).requireComplete() }
    try ApplicationInventory().requireComplete()
    let f = try Fixture(), file = try f.file("com.example.orphan")
    let entry = MaintenanceEntry(url: file, kind: .orphan, bytes: 7, identity: try #require(MaintenanceIdentity(file)), evidence: "fixture", defaultSelected: false, blocked: nil, agentLabel: nil, originalLinkTarget: nil, ownerID: "com.example.orphan")
    let plan = MaintenancePlan(title: "fixture", app: nil, entries: [entry])
    do {
        _ = try MaintenanceExecutor.execute(plan, selection: [entry.id], historyDirectory: f.root.appendingPathComponent("history"), inventoryLoader: { ApplicationInventory(cancelled: true) })
        Issue.record("Incomplete inventory authorized a mutation")
    } catch { #expect(error.localizedDescription.contains("清单不完整")) }
    #expect(MaintenanceIdentity(file) == entry.identity)
}

@Test func sharedEmbeddedIdentifiersBlockExclusiveOwnership() throws {
    let f = try Fixture()
    let a = try f.app("One", id: "com.example.one", helper: "com.example.shared")
    let b = try f.app("Two", id: "com.example.two", helper: "com.example.shared")
    let evidence = UninstallDiscovery.ownershipEvidence(a, inventory: [a, b])
    #expect(evidence.complete)
    #expect(evidence.reason(for: "com.example.shared") != nil)
    #expect(evidence.reason(for: "com.example.one") == nil)
    let unknown = UninstallDiscovery.ownershipEvidence(a, inventory: [a, b], issues: [MaintenanceIssue(path: "/offline", message: "offline")])
    #expect(unknown.reason(for: "com.example.one") != nil)
}

@Test func selectiveRecoveryStaysPartialUntilEveryEntryIsRestored() throws {
    let f = try Fixture(), receipt = try f.receipt(), history = f.root.appendingPathComponent("history")
    try MaintenanceHistory.save(receipt, directory: history)
    let partial = try MaintenanceHistory.restore(receipt, directory: history, selectedPaths: [receipt.files[0].originalPath], validate: f.validate)
    #expect(partial.state == .partialRestore)
    #expect(partial.restoredCount == 1)
    #expect(partial.recoverableCount == 1)
    let all = try MaintenanceHistory.restore(partial, directory: history, validate: f.validate)
    #expect(all.state == .restored)
    #expect(all.restoredCount == 2)
}

@Test func conflictDoesNotLeaveFalsePendingOrPreventOtherRecovery() throws {
    let f = try Fixture(), receipt = try f.receipt(), history = f.root.appendingPathComponent("history")
    _ = try f.file("a", Data("keep".utf8))
    try MaintenanceHistory.save(receipt, directory: history)
    let result = try MaintenanceHistory.restore(receipt, directory: history, validate: f.validate)
    #expect(result.state == .partialRestore)
    #expect(result.pendingPath == nil)
    #expect(result.restoredCount == 1)
    #expect(try Data(contentsOf: f.root.appendingPathComponent("a")) == Data("keep".utf8))
}

@Test func recoveryReconcilesCrashAfterMoveBeforeDatabaseCommit() throws {
    let f = try Fixture(), history = f.root.appendingPathComponent("history")
    var receipt = try f.receipt()
    let item = receipt.files[0]
    try FileManager.default.moveItem(atPath: try #require(item.trashPath), toPath: item.originalPath)
    receipt.state = .restoring; receipt.pendingPath = item.originalPath
    try MaintenanceHistory.save(receipt, directory: history)
    let result = try MaintenanceHistory.restore(receipt, directory: history, validate: f.validate)
    #expect(result.state == .restored)
    #expect(result.restoredCount == 2)
    #expect(result.pendingPath == nil)
}

@Test func pendingRecoveryHandlesMissingStageAndRefusesLiveWork() throws {
    let f = try Fixture(), pending = f.root.appendingPathComponent("pending")
    let original = try f.file("Library/Developer/Xcode/DerivedData/ModuleCache.noindex/ABC/test.pcm")
    let id = UUID(), stage = original.deletingLastPathComponent().appendingPathComponent(".CherryJunk-" + id.uuidString)
    let record = JunkPendingRecord(id: id, originalPath: original.path, stageDirectory: stage.path, identity: try #require(JunkFileIdentity(at: original)), created: Date().addingTimeInterval(-10), pid: getpid())
    #expect(SafeJunkPolicy.recognizes(original, environment: JunkEnvironment(home: f.root)))
    #expect(SafeJunkPolicy.isPhysicalPath(original.deletingLastPathComponent()))
    try JunkPendingStore.save(record, directory: pending)
    JunkPendingStore.begin(id)
    #expect(throws: AnalysisError.self) { try JunkPendingStore.restore(record, environment: JunkEnvironment(home: f.root), directory: pending) }
    JunkPendingStore.end(id)
    try JunkPendingStore.restore(record, environment: JunkEnvironment(home: f.root), directory: pending)
    #expect(try JunkPendingStore.records(directory: pending).isEmpty)
    #expect(FileManager.default.fileExists(atPath: original.path))
}

@Test func duplicateCatalogAndKeeperCacheRejectChangedContent() throws {
    let f = try Fixture(), data = Data(repeating: 65, count: 200_000)
    _ = try f.file("a.bin", data); _ = try f.file("b.bin", data); _ = try f.file("c.bin", data)
    let result = try FileAnalysis.duplicates(f.root, progress: ScanProgress())
    let group = try #require(result.groups.first)
    #expect(group.files.count == 3)
    let keeper = group.files[0], file = group.files[1], other = group.files[2]
    var cache: [String: FileIdentity] = [:]
    let selected: Set<String> = [file.id, other.id]
    try FileAnalysis.validateRemoval(file, result: result, selected: selected, mode: .duplicates, keeperCache: &cache)
    #expect(cache.count == 1)
    try Data(repeating: 66, count: data.count).write(to: keeper.url)
    #expect(throws: AnalysisError.self) { try FileAnalysis.validateRemoval(other, result: result, selected: selected, mode: .duplicates, keeperCache: &cache) }
}

@Test func photoPaginationIsOrderedBoundedAndContinuesWithoutRepeating() throws {
    let f = try Fixture()
    for name in ["c.jpg", "a.jpg", "e.jpg", "b.jpg", "d.jpg"] { _ = try f.file(name) }
    let first = try PhotoAnalysis.page(f.root, progress: ScanProgress(), limit: 2)
    let second = try PhotoAnalysis.page(f.root, progress: ScanProgress(), after: first.next, limit: 2)
    let third = try PhotoAnalysis.page(f.root, progress: ScanProgress(), after: second.next, limit: 2)
    #expect((first.files + second.files + third.files).map(\.name) == ["a.jpg", "b.jpg", "c.jpg", "d.jpg", "e.jpg"])
    #expect(third.next == nil)
}

@Test func archiveOutputRejectsLinksAndHonorsCancellation() throws {
    let f = try Fixture()
    _ = try f.file("output/regular")
    let output = f.root.appendingPathComponent("output")
    try FileManager.default.createSymbolicLink(at: output.appendingPathComponent("escape"), withDestinationURL: f.root)
    #expect(throws: FinderToolError.self) { try SevenZipCodec.checkOutput(output) }
    #expect(throws: CancellationError.self) { try SevenZipCodec.checkOutput(output, stopped: { true }) }
}

@Test func nativeActivitySnapshotContainsTheCurrentExecutable() {
    let snapshot = JunkActivityReader.capture()
    #expect(snapshot.processNames.contains(ProcessInfo.processInfo.processName))
}

@Test func trashReceiptSettlesPendingEvenWhenPhaseUpdateWasInterrupted() throws {
    let f = try Fixture(), pending = f.root.appendingPathComponent("pending"), history = f.root.appendingPathComponent("history")
    let original = try f.file("Library/Developer/Xcode/DerivedData/ModuleCache.noindex/ABC/test.pcm")
    let identity = try #require(JunkFileIdentity(at: original))
    let id = UUID(), stage = original.deletingLastPathComponent().appendingPathComponent(".CherryJunk-" + id.uuidString)
    try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
    let trash = f.root.appendingPathComponent("trash/item.pcm")
    try FileManager.default.createDirectory(at: trash.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.moveItem(at: original, to: trash)
    let receipt = RemovalReceipt(id: UUID(), date: Date(), title: "fixture", appID: nil, files: [TrashedEntry(originalPath: original.path, trashPath: trash.path, identity: try #require(MaintenanceIdentity(trash)), kind: .cache, agentLabel: nil)], failures: [], remaining: [], notes: [], state: .running)
    try MaintenanceHistory.save(receipt, directory: history)
    let record = JunkPendingRecord(id: id, originalPath: original.path, stageDirectory: stage.path, identity: identity, created: Date().addingTimeInterval(-10), pid: getpid(), phase: .staged, receiptID: receipt.id)
    try JunkPendingStore.save(record, directory: pending)
    let remaining = try JunkPendingStore.reconcileCompleted(environment: JunkEnvironment(home: f.root), directory: pending, historyDirectory: history, isTrash: { $0.path == trash.path })
    #expect(remaining.isEmpty)
    #expect(try JunkPendingStore.records(directory: pending).isEmpty)
    #expect(FileManager.default.fileExists(atPath: trash.path))
    #expect(!FileManager.default.fileExists(atPath: original.path))
    #expect(!FileManager.default.fileExists(atPath: stage.path))
}

@Test func identicalPhotosPassVisionVerificationWithoutJoiningDifferentAspectRatios() throws {
    let f = try Fixture()
    func image(_ name: String, width: Int, height: Int) throws -> URL {
        let url = f.root.appendingPathComponent(name)
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for y in stride(from: 0, to: height, by: 16) {
            for x in stride(from: 0, to: width, by: 16) {
                context.setFillColor(CGColor(red: CGFloat((x * 7 + y * 3) % 251) / 251, green: CGFloat((x * 13 + y * 5) % 239) / 239, blue: CGFloat((x * 3 + y * 17) % 241) / 241, alpha: 1))
                context.fill(CGRect(x: x, y: y, width: 16, height: 16))
            }
        }
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }
    let a = try image("a.png", width: 256, height: 192)
    try FileManager.default.copyItem(at: a, to: f.root.appendingPathComponent("b.png"))
    _ = try image("portrait.png", width: 192, height: 256)
    let result = try PhotoAnalysis.scan(f.root, progress: ScanProgress())
    #expect(result.groups.count == 1)
    #expect(Set(try #require(result.groups.first).files.map(\.name)) == ["a.png", "b.png"])
    #expect(!result.cancelled)
}

@Test func slowArchiveDirectoryCheckDoesNotBlockSafetyPolling() throws {
    let f = try Fixture(), entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    let monitor = ArchiveOutputMonitor(f.root, check: { _, stopped, _ in
        entered.signal()
        _ = release.wait(timeout: .now() + 3)
        if stopped() { throw CancellationError() }
    })
    defer { monitor.cancel(); release.signal() }
    try monitor.poll(now: 0)
    #expect(entered.wait(timeout: .now() + 2) == .success)
    let began = ProcessInfo.processInfo.systemUptime
    for index in 0..<100 { try monitor.poll(now: Double(index + 1)) }
    #expect(ProcessInfo.processInfo.systemUptime - began < 0.1)
}
