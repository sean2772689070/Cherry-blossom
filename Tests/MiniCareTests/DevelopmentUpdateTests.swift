import Foundation
import Testing
@testable import MiniCareDevelopment

private func updateFixture(_ tool: DevelopmentTool, current: String, target: String, channel: DevelopmentReleaseChannel = .stable) -> (DevelopmentSnapshot, DevelopmentUpdateReport, DevelopmentRelease) {
    let entry = DevelopmentEnvironment(tool: tool, installations: [], configuredVersions: [current], requestedVersions: [current])
    let snapshot = DevelopmentSnapshot(environments: [entry], managers: ["mise": "/fixture/mise", "uv": "/fixture/uv", "rustup": "/fixture/rustup"])
    let release = DevelopmentRelease(version: target, channel: channel)
    let report = DevelopmentUpdateReport(tools: [DevelopmentToolUpdates(tool: tool, current: current, releases: [release])])
    return (snapshot, report, release)
}

@Test func latestLTSAcrossMajorVersionsIsRecommendedInsteadOfPreview() throws {
    let node = Data("""
    [
      {"version":"v24.15.0","lts":"Old","files":["osx-arm64-tar"]},
      {"version":"v26.0.0","lts":"New","files":["osx-arm64-tar"]},
      {"version":"v27.0.0","lts":false,"files":["osx-arm64-tar"]},
      {"version":"v28.0.0-alpha.1","lts":false,"files":["osx-arm64-tar"]}
    ]
    """.utf8)
    let releases = try DevelopmentVersions.nodeReleases(node, available: ["24.15.0", "26.0.0", "27.0.0", "28.0.0-alpha.1"])
    let update = DevelopmentToolUpdates(tool: .node, current: "24.0.0", releases: releases)
    #expect(update.recommended?.version == "26.0.0")
    #expect(update.recommended?.channel == .lts)
    #expect(releases.first { $0.channel == .stable }?.version == "27.0.0")
    #expect(releases.first { $0.channel == .preview }?.version == "28.0.0-alpha.1")
    let ahead = DevelopmentToolUpdates(tool: .node, current: "27.0.0", releases: releases)
    #expect(ahead.recommended == nil)
}

@Test func unconfirmedLTSOrUnavailableManagerVersionDoesNotProduceRecommendation() {
    let data = Data("[{\"version\":\"v26.0.0\",\"lts\":\"New\",\"files\":[\"osx-arm64-tar\"]}]".utf8)
    #expect(throws: DevelopmentError.self) { try DevelopmentVersions.nodeReleases(data, available: ["24.0.0"]) }
    #expect(throws: DevelopmentError.self) { try DevelopmentVersions.nodeReleases(Data("[]".utf8), available: []) }
}

@Test func previewClassificationAndNumericVersionComparisonAreSeparate() {
    for value in ["3.15.0b3", "3.16.0a1", "27.0.0-alpha.1", "11.0.100-rc.3", "2.5.0-Beta2", "26.0.0-ea"] {
        #expect(DevelopmentVersions.isPreview(value), "\(value)")
    }
    #expect(!DevelopmentVersions.isPreview("26.13.0"))
    #expect(DevelopmentVersions.isPreview("2.0.0", reported: true))
    #expect(DevelopmentVersions.newer("26.0.0", than: "24.99.99", tool: .node))
    #expect(DevelopmentVersions.newer("3.15.0", than: "3.15.0b3", tool: .python))
    #expect(!DevelopmentVersions.newer("3.15.0b3", than: "3.15.0", tool: .python))
    #expect(DevelopmentVersions.newer("2.5.0-Beta10", than: "2.5.0-Beta2", tool: .kotlin))
    #expect(!DevelopmentVersions.newer("nightly", than: "1.97.0", tool: .rust))
}

@Test func javaVendorRemainsConsistentAndOfficialZuluLTSIsIntersectedWithMise() throws {
    let versions = ["zulu-25.36.205.0", "zulu-25.38.109.0", "zulu-27.30.109.0", "temurin-99.0.0"].map { DevelopmentRemoteVersion(version: $0, prerelease: nil) }
    let releases = DevelopmentVersions.latest(versions, tool: .java, current: "zulu-25.36.205.0")
    #expect(releases.first?.version == "zulu-27.30.109.0")
    let metadata = Data("[{\"distro_version\":[25,38,109,0]},{\"distro_version\":[29,1,1,0]}]".utf8)
    let lts = try DevelopmentVersions.zuluLTS(metadata, available: Set(versions.map(\.version)))
    #expect(lts?.version == "zulu-25.38.109.0")
    #expect(lts?.channel == .lts)
}

@Test func historicPreviewsAndAliasesAreNotOfferedAsLatestPreview() {
    let versions = ["1.0.0-alpha.2", "1.99.1", "beta", "stable"].map { DevelopmentRemoteVersion(version: $0, prerelease: nil) }
    let releases = DevelopmentVersions.latest(versions, tool: .rust, current: "1.97.0")
    #expect(releases.count == 1)
    #expect(releases[0].version == "1.99.1")
    #expect(releases[0].channel == .stable)
}

@Test func updatePlanUsesOriginalManagerForNewUninstalledVersions() throws {
    let (snapshot, report, release) = updateFixture(.node, current: "24.15.0", target: "26.13.0", channel: .lts)
    let plan = try DevelopmentPlanner.updatePlan(tool: .node, release: release, snapshot: snapshot, report: report)
    #expect(plan.commands.count == 1)
    #expect(plan.commands[0].executable == "/fixture/mise")
    #expect(plan.commands[0].arguments == ["use", "--global", "--pin", "node@26.13.0"])
    #expect(plan.remoteRelease == release)
    #expect(throws: DevelopmentError.self) { try DevelopmentPlanner.plan(tool: .node, version: "26.13.0", snapshot: snapshot) }
}

@Test func pythonUpdateUsesUVAndRustUpdateKeepsMiseRustupOrder() throws {
    let (python, pythonReport, pythonRelease) = updateFixture(.python, current: "3.14.4", target: "3.15.0")
    let pythonPlan = try DevelopmentPlanner.updatePlan(tool: .python, release: pythonRelease, snapshot: python, report: pythonReport)
    #expect(pythonPlan.commands.allSatisfy { $0.executable == "/fixture/uv" })
    let (rust, rustReport, rustRelease) = updateFixture(.rust, current: "1.97.0", target: "1.99.1")
    let rustPlan = try DevelopmentPlanner.updatePlan(tool: .rust, release: rustRelease, snapshot: rust, report: rustReport)
    #expect(rustPlan.commands.map(\.executable) == ["/fixture/mise", "/fixture/rustup"])
}

@Test func previewRequiresAnExplicitPreviewPlanAndIsNeverRecommended() throws {
    let (snapshot, report, release) = updateFixture(.node, current: "24.15.0", target: "27.0.0-alpha.1", channel: .preview)
    #expect(report.updateCount == 0)
    #expect(report.fingerprints.isEmpty)
    let plan = try DevelopmentPlanner.updatePlan(tool: .node, release: release, snapshot: snapshot, report: report)
    #expect(plan.remoteRelease?.channel == .preview)
}

@Test func expiredFailedChangedAndDowngradeReportsCannotAuthorizeUpdates() {
    let (snapshot, report, release) = updateFixture(.node, current: "24.15.0", target: "26.13.0", channel: .lts)
    var expired = report; expired.checkedAt = Date().addingTimeInterval(-90000)
    #expect(throws: DevelopmentError.self) { try DevelopmentPlanner.updatePlan(tool: .node, release: release, snapshot: snapshot, report: expired) }
    var failed = report; failed.tools[0].issue = "network unavailable"
    #expect(failed.updateCount == 0)
    #expect(throws: DevelopmentError.self) { try DevelopmentPlanner.updatePlan(tool: .node, release: release, snapshot: snapshot, report: failed) }
    var changed = snapshot; changed.environments[0].configuredVersions = ["26.13.0"]
    #expect(throws: DevelopmentError.self) { try DevelopmentPlanner.updatePlan(tool: .node, release: release, snapshot: changed, report: report) }
    let (ahead, oldReport, older) = updateFixture(.node, current: "27.0.0", target: "26.13.0", channel: .lts)
    #expect(throws: DevelopmentError.self) { try DevelopmentPlanner.updatePlan(tool: .node, release: older, snapshot: ahead, report: oldReport) }
}

@Test func notificationFingerprintIsStableButChangesWithNewRecommendation() {
    let (_, report, _) = updateFixture(.node, current: "24.15.0", target: "26.13.0", channel: .lts)
    #expect(report.fingerprints == ["node:24.15.0:lts:26.13.0"])
    var later = report; later.checkedAt = Date().addingTimeInterval(900)
    #expect(later.fingerprints == report.fingerprints)
    later.tools[0].releases = [DevelopmentRelease(version: "26.14.0", channel: .lts)]
    #expect(later.fingerprints != report.fingerprints)
    later.tools[0].issue = "failed"
    #expect(later.cacheDuration == 3600)
    #expect(report.cacheDuration == 86400)
}

@Test func pythonUpdatesOnlyOfferUVDownloadableOrUVOwnedInterpreters() throws {
    let data = Data("""
    [
      {"version":"3.15.0","path":"/fixture/brew/python3","implementation":"cpython","variant":"default","url":null},
      {"version":"3.14.6","path":null,"implementation":"cpython","variant":"default","url":"https://fixture.invalid/python"},
      {"version":"3.13.13","path":".local/uv/python3","implementation":"cpython","variant":"default","url":null},
      {"version":"3.16.0a1","path":null,"implementation":"cpython","variant":"freethreaded","url":"https://fixture.invalid/threaded"}
    ]
    """.utf8)
    let records = try JSONDecoder().decode([UVDevelopmentVersion].self, from: data)
    let versions = DevelopmentVersions.pythonVersions(records, ownedPaths: ["/fixture/home/.local/uv/python3"], home: URL(fileURLWithPath: "/fixture/home"))
    #expect(versions.map(\.version) == ["3.14.6", "3.13.13"])
}
