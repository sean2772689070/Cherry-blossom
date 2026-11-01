import Foundation
import Darwin
import CryptoKit
import Testing
@testable import MiniCareCore

private final class JunkFixture {
    let root: URL
    let home: URL
    let environment: JunkEnvironment
    let cache: URL
    init() throws {
        let pointer = realpath(FileManager.default.temporaryDirectory.path, nil)!
        let physical = URL(fileURLWithPath: String(cString: pointer)); free(pointer)
        root = physical.appendingPathComponent("JunkTests-" + UUID().uuidString)
        home = root.appendingPathComponent("用户目录")
        environment = JunkEnvironment(home: home)
        cache = home.appendingPathComponent("Library/Caches/Google/Chrome/Default/Cache/Cache_Data")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    deinit { try? FileManager.default.removeItem(at: root) }
    func old(_ url: URL, days: Int = 100) throws {
        var times = [timeval(tv_sec: Int(Date().timeIntervalSince1970) - days * 86400, tv_usec: 0),timeval(tv_sec: Int(Date().timeIntervalSince1970) - days * 86400, tv_usec: 0)]
        #expect(utimes(url.path, &times) == 0)
    }
    func chromium(_ name: String = "0123456789abcdef_0", days: Int = 100) throws -> URL {
        let file = cache.appendingPathComponent(name), key = Data("https://example.invalid/cache".utf8)
        var data = Data()
        func put(_ value: UInt64, _ bytes: Int) { for shift in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (shift * 8))) } }
        put(0xfcfb6d1ba7725c30,8); put(9,4); put(UInt64(key.count),4); put(0,4); put(0,4)
        data.append(key); data.append(Data(repeating: 42, count: 100)); put(0xf4fa6f45970d41d8,8); put(0,4); put(0,4); put(0,4); put(0,4)
        try data.write(to: file); try old(file, days: days); return file
    }
    func scan(protection: JunkProtectionSettings = .init(), activity: JunkActivity = .init(), days: Int = 30) -> JunkScanResult { SafeJunkScanner.scan(environment: environment, protection: protection, activity: activity, minimumDays: days) }
}

@Test func junkOnlyRecognizesVerifiedCacheAndKeepsDocumentsDatabasesAndUnknownContent() throws {
    let fixture = try JunkFixture(), valid = try fixture.chromium()
    for name in ["important.pdf", "session.db", "Cookies", "notes.md", "aabbccddeeff0011_0", "f_000001"] {
        let file = fixture.cache.appendingPathComponent(name); try Data("important user data".utf8).write(to: file); try fixture.old(file)
    }
    let documents = fixture.home.appendingPathComponent("Documents")
    try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
    try Data("important".utf8).write(to: documents.appendingPathComponent("0123456789abcdef_0"))
    let result = fixture.scan()
    #expect(result.issues.isEmpty, "\(result.issues)")
    #expect(result.candidates.map(\.url) == [valid])
    #expect(!result.cancelled && result.protected >= 6)
}
@Test func junkRetainsRecentAccessEvenWhenModificationIsOld() throws {
    let fixture = try JunkFixture(), file = try fixture.chromium()
    var times = [timeval(tv_sec: Int(Date().timeIntervalSince1970), tv_usec: 0),timeval(tv_sec: Int(Date().timeIntervalSince1970) - 100 * 86400, tv_usec: 0)]
    #expect(utimes(file.path, &times) == 0)
    #expect(fixture.scan().candidates.isEmpty)
}
@Test func junkHonorsProtectionAtScanAndAgainAtExecution() throws {
    let fixture = try JunkFixture(), file = try fixture.chromium(), scan = fixture.scan()
    let candidate = try #require(scan.candidates.first)
    var protection = JunkProtectionSettings(); protection.paths = [fixture.cache.path]
    #expect(fixture.scan(protection: protection).candidates.isEmpty)
    #expect(throws: (any Error).self) { _ = try SafeJunkPolicy.validate(candidate, environment: fixture.environment, protection: protection, activity: .init()) }
    #expect(FileManager.default.fileExists(atPath: file.path))
}
@Test func junkRejectsSymlinkRootAndHardLinkedFiles() throws {
    let fixture = try JunkFixture(), file = try fixture.chromium()
    try FileManager.default.linkItem(at: file, to: fixture.root.appendingPathComponent("important-copy"))
    #expect(fixture.scan().candidates.isEmpty)
    try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("important-copy"))
    let moved = fixture.root.appendingPathComponent("migrated-cache")
    try FileManager.default.moveItem(at: fixture.cache, to: moved)
    try FileManager.default.createSymbolicLink(at: fixture.cache, withDestinationURL: moved)
    let result = fixture.scan()
    #expect(result.candidates.isEmpty && !result.issues.isEmpty)
}
@Test func junkRejectsChangedFileOrParentAfterScan() throws {
    let fixture = try JunkFixture(), file = try fixture.chromium(), candidate = try #require(fixture.scan().candidates.first)
    try Data("important replacement".utf8).write(to: file)
    #expect(throws: (any Error).self) { _ = try SafeJunkPolicy.validate(candidate, environment: fixture.environment, protection: .init(), activity: .init()) }
    _ = try fixture.chromium()
    let fresh = try #require(fixture.scan().candidates.first)
    let moved = fixture.root.appendingPathComponent("old-cache")
    try FileManager.default.moveItem(at: fixture.cache, to: moved)
    try FileManager.default.createDirectory(at: fixture.cache, withIntermediateDirectories: false)
    _ = try fixture.chromium()
    #expect(throws: (any Error).self) { _ = try SafeJunkPolicy.validate(fresh, environment: fixture.environment, protection: .init(), activity: .init()) }
}
@Test func junkRejectsRunningOwnerOrUnreliableActivity() throws {
    let fixture = try JunkFixture(); _ = try fixture.chromium()
    let activity = JunkActivity(bundleIDs: ["com.google.Chrome"], processNames: ["Google Chrome Helper (Renderer)"])
    let candidate = try #require(fixture.scan(activity: activity).candidates.first)
    #expect(candidate.blocked != nil)
    #expect(throws: (any Error).self) { _ = try SafeJunkPolicy.validate(candidate, environment: fixture.environment, protection: .init(), activity: activity) }
    #expect(throws: (any Error).self) { _ = try SafeJunkPolicy.validate(candidate, environment: fixture.environment, protection: .init(), activity: JunkActivity(reliable: false)) }
}
@Test func junkStagingIsAnchoredAndRollbackNeverOverwritesConflict() throws {
    let fixture = try JunkFixture(), file = try fixture.chromium(), candidate = try #require(fixture.scan().candidates.first)
    let lease = try SafeJunkPolicy.validate(candidate, environment: fixture.environment, protection: .init(), activity: .init())
    let stage = try lease.createStage(id: UUID()); try stage.stage(); try stage.verifyStaged()
    #expect(!FileManager.default.fileExists(atPath: file.path))
    try Data("important new file".utf8).write(to: file)
    #expect(throws: (any Error).self) { try stage.rollback() }
    #expect(try String(contentsOf: file, encoding: .utf8) == "important new file")
    #expect(FileManager.default.fileExists(atPath: stage.file.path))
}
@Test func junkDoesNotAcceptFilenameAloneForContentAddressedCaches() throws {
    let fixture = try JunkFixture(), data = Data("package cache fixture".utf8)
    let digest = SHA512.hash(data: data).map { String(format: "%02x",$0) }.joined()
    let npm = fixture.home.appendingPathComponent(".npm/_cacache/content-v2/sha512")
    let parts = [String(digest.prefix(2)), String(digest.dropFirst(2).prefix(2)), String(digest.dropFirst(4))]
    let parent = npm.appendingPathComponent(parts[0]).appendingPathComponent(parts[1]); try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions:0o700])
    let valid = parent.appendingPathComponent(parts[2]); try data.write(to: valid); try fixture.old(valid)
    let bad = parent.appendingPathComponent(String(repeating:"a",count:124)); try Data("important".utf8).write(to: bad); try fixture.old(bad)
    let result = fixture.scan()
    #expect(result.candidates.map(\.url) == [valid])
}
@Test func junkCorruptProtectionFailsClosedAndValidBackupCanRecover() throws {
    let fixture = try JunkFixture(), file = fixture.root.appendingPathComponent("protection.json")
    try Data("broken".utf8).write(to:file)
    #expect(throws: (any Error).self) { try JunkProtectionSettings.load(at:file) }
    var settings = JunkProtectionSettings(); settings.paths = [fixture.cache.path]
    try settings.save(at:file); try Data("broken".utf8).write(to:file)
    #expect(try JunkProtectionSettings.load(at:file).protects(fixture.cache))
}
@Test func junkScannerCancellationDoesNotAuthorizeIncompleteResults() async throws {
    let fixture = try JunkFixture(); _ = try fixture.chromium()
    let task = Task { SafeJunkScanner.scan(environment: fixture.environment) }; task.cancel()
    let result = await task.value
    #expect(result.cancelled && result.candidates.isEmpty)
}

@Test func junkRejectsTaggedOrExecutableCacheFiles() throws {
    let fixture = try JunkFixture(), file = try fixture.chromium()
    #expect(chmod(file.path,0o700)==0)
    #expect(fixture.scan().candidates.isEmpty)
    #expect(chmod(file.path,0o600)==0)
    try fixture.old(file)
    let tags=try PropertyListSerialization.data(fromPropertyList:["重要"],format:.binary,options:0)
    let set=tags.withUnsafeBytes { raw in setxattr(file.path,"com.apple.metadata:_kMDItemUserTags",raw.baseAddress,raw.count,0,XATTR_NOFOLLOW) }
    #expect(set==0)
    #expect(fixture.scan().candidates.isEmpty)
}
@Test func junkValidatesGoContentAndKeepsFuzzAndSource() throws {
    let fixture=try JunkFixture(), data=Data("go compiled cache".utf8)
    let hash=SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
    let root=fixture.home.appendingPathComponent("Library/Caches/go-build"), parent=root.appendingPathComponent(String(hash.prefix(2)))
    try FileManager.default.createDirectory(at:parent,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
    let file=parent.appendingPathComponent(hash+"-d");try data.write(to:file);try fixture.old(file)
    let fuzz=root.appendingPathComponent("fuzz");try FileManager.default.createDirectory(at:fuzz,withIntermediateDirectories:false)
    try data.write(to:fuzz.appendingPathComponent(hash+"-d"))
    #expect(fixture.scan().candidates.map(\.url)==[file])
}
@Test func junkProtectionBackupSurvivesMissingPrimary() throws {
    let fixture=try JunkFixture(), file=fixture.root.appendingPathComponent("protection.json")
    var settings=JunkProtectionSettings();settings.paths=[fixture.cache.path];try settings.save(at:file)
    try FileManager.default.removeItem(at:file)
    #expect(try JunkProtectionSettings.load(at:file).protects(fixture.cache))
}
