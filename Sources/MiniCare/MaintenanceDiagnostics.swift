import Foundation
import AppKit
import Darwin
import MiniCareCore
import CNativeSensors

/// Exercises real discovery, Trash and restore using generated fixtures only.
/// No installed user app is removed or modified.
enum MaintenanceDiagnostics {
    static func run() async {
        let data = await Task.detached(priority: .utility) {
            try? JSONSerialization.data(withJSONObject: runFixtures(), options: [.prettyPrinted, .sortedKeys])
        }.value
        guard let data else { print("MAINTENANCE_DIAGNOSTICS_ERROR=Cannot encode report"); return }
        if let path = ProcessInfo.processInfo.environment["MINICARE_MAINTENANCE_OUTPUT"] {
            try? data.write(to: URL(fileURLWithPath: path))
        }
        print(String(decoding: data, as: UTF8.self))
    }

    private static func runFixtures() -> [String: Any] {
        let fm = FileManager.default
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let id = "dev.cherryblossom.fixture." + nonce
        let name = "CherryBlossomFixture-" + nonce
        let root = fm.temporaryDirectory.appendingPathComponent(name)
        let history = root.appendingPathComponent("history")
        var checks: [String: Bool] = [:]
        var details: [String: Any] = [:]
        var cleanup: [URL] = [root]
        let previous = UserDefaults.standard.stringArray(forKey: "applicationSearchFolders") ?? []
        defer {
            UserDefaults.standard.set(previous, forKey: "applicationSearchFolders")
            for path in cleanup.reversed() { try? fm.removeItem(at: path) }
        }
        func makeApp(_ file: String, _ identifier: String, _ version: String = "1.0") throws -> InstalledApp {
            let url = root.appendingPathComponent(file + ".app")
            try fm.createDirectory(at: url.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: url.appendingPathComponent("Contents/MacOS/fixture"))
            let info = ["CFBundleIdentifier": identifier, "CFBundleName": file, "CFBundleDisplayName": file,
                        "CFBundleVersion": version, "CFBundleShortVersionString": version, "CFBundleExecutable": "fixture", "CFBundlePackageType": "APPL"]
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try data.write(to: url.appendingPathComponent("Contents/Info.plist"))
            return InstalledApp(name: file, bundleID: identifier, version: version, url: url)
        }
        func file(_ url: URL, _ text: String = "fixture") throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            if !url.path.hasPrefix(root.path + "/") { cleanup.append(url) }
        }
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            UserDefaults.standard.set(previous + [root.path], forKey: "applicationSearchFolders")
            let app = try makeApp(name, id)
            let copy = try makeApp(name + " Copy", id, "2.0")
            let inventory = FileServices.applications()
            checks["custom_root_discovers_fixture"] = inventory.contains { $0.url.path == app.url.path }
            checks["duplicate_versions_grouped"] = UninstallDiscovery.duplicateGroups(inventory).contains { $0.bundleID == id && $0.apps.count == 2 && $0.apps.first?.version == "2.0" }
            let cache = FileServices.home.appendingPathComponent("Library/Caches/" + id)
            let support = FileServices.home.appendingPathComponent("Library/Application Support/" + id)
            let preferences = FileServices.home.appendingPathComponent("Library/Preferences/" + id + ".plist")
            let container = FileServices.home.appendingPathComponent("Library/Containers/" + id)
            try file(cache.appendingPathComponent("cache.bin")); cleanup.append(cache)
            try file(support.appendingPathComponent("database.bin")); cleanup.append(support)
            try file(preferences)
            try file(container.appendingPathComponent("Data/fixture.bin")); cleanup.append(container)
            let sharedPlan = UninstallDiscovery.prepare(app, inventory: inventory)
            checks["duplicate_preserves_shared_data"] = sharedPlan.entries.contains { $0.url.path == support.path && $0.blocked != nil && !$0.defaultSelected }
            try fm.removeItem(at: copy.url)
            let singleInventory = inventory.filter { $0.url.path != copy.url.path }
            let plan = UninstallDiscovery.prepare(app, inventory: singleInventory)
            checks["deep_data_includes_cache_support_preferences_container"] = [cache, support, preferences, container].allSatisfy { url in plan.entries.contains { $0.url.path == url.path && $0.defaultSelected && $0.blocked == nil } }
            checks["all_exclusive_data_selected_by_default"] = plan.entries.allSatisfy { $0.defaultSelected || $0.blocked != nil }
            checks["does_not_target_home_or_vendor_parent"] = !plan.entries.contains { $0.url == FileServices.home || $0.url.lastPathComponent == "Application Support" || $0.url.path == "/Library" }
            if let item = plan.entries.first(where: { $0.url.path == preferences.path }) {
                try Data("changed".utf8).write(to: preferences)
                do { try MaintenanceExecutor.validate(item); checks["rejects_file_changed_after_preview"] = false }
                catch { checks["rejects_file_changed_after_preview"] = true }
            }
            let agent = FileServices.home.appendingPathComponent("Library/LaunchAgents/" + id + ".plist")
            let agentData: [String: Any] = ["Label": id, "ProgramArguments": [app.url.appendingPathComponent("Contents/MacOS/fixture").path], "RunAtLoad": false]
            try file(agent, "")
            try PropertyListSerialization.data(fromPropertyList: agentData, format: .xml, options: 0).write(to: agent)
            let agentPlan = UninstallDiscovery.prepare(app, inventory: singleInventory)
            checks["user_launch_agent_matched_by_program"] = agentPlan.entries.contains { $0.url.path == agent.path && $0.kind == .agent && $0.agentLabel == id && $0.defaultSelected }
            let safePlan = UninstallDiscovery.prepare(app, inventory: singleInventory)
            details["fixture_plan"] = safePlan.entries.map { ["path": $0.url.path, "blocked": $0.blocked ?? "", "kind": $0.kind.rawValue] }
            // A failed component keeps the app in place and writes an actionable
            // receipt; a subsequent preview can process the remaining items.
            let allSelection = Set(safePlan.entries.filter { $0.blocked == nil }.map(\.id))
            let attempt = try MaintenanceExecutor.execute(safePlan, selection: allSelection, historyDirectory: history)
            cleanup += attempt.files.compactMap { $0.trashPath }.map { URL(fileURLWithPath: $0) }
            checks["container_access_failure_preserves_app_and_reports_path"] = attempt.failures.isEmpty
                ? !UninstallDiscovery.exists(app.url)
                : UninstallDiscovery.exists(app.url) && attempt.failures.contains(where: { $0.hasPrefix(container.path) })
            _ = try MaintenanceHistory.restore(attempt, directory: history)
            let retryPlan = UninstallDiscovery.prepare(app, inventory: singleInventory)
            details["container_is_deletable"] = fm.isDeletableFile(atPath: container.path)
            // Exercise ordinary data first; app-data privacy is checked separately.
            let selected = Set(retryPlan.entries.filter { $0.blocked == nil && $0.kind != .container }.map(\.id))
            let receipt = try MaintenanceExecutor.execute(retryPlan, selection: selected, historyDirectory: history)
            details["fixture_failures"] = receipt.failures
            details["fixture_remaining"] = receipt.remaining
            cleanup += receipt.files.compactMap { $0.trashPath }.map { URL(fileURLWithPath: $0) }
            checks["moves_generated_app_and_deep_data_to_trash"] = receipt.failures.isEmpty && receipt.files.count >= 5 && !UninstallDiscovery.exists(app.url) && !UninstallDiscovery.exists(support)
            checks["receipt_survives_reload"] = MaintenanceHistory.load(directory: history).first?.files.count == receipt.files.count
            checks["post_remove_paths_checked"] = receipt.remaining.count == 1 && receipt.remaining.first?.hasPrefix(container.path) == true
            // An isolated leftover with a fresh identifier is never an installed app.
            let orphanID = "dev.cherryblossom.orphan." + nonce
            let orphan = FileServices.home.appendingPathComponent("Library/Caches/" + orphanID)
            try file(orphan.appendingPathComponent("fixture.bin")); cleanup.append(orphan)
            let orphanStart = Date()
            let orphanScan = MaintenanceScans.orphans(inventory: inventory, progress: ScanProgress())
            checks["orphan_scan_finds_generated_orphan"] = orphanScan.entries.contains { $0.url.path == orphan.path && !$0.defaultSelected }
            checks["orphan_scan_keeps_installed_app_data"] = !orphanScan.entries.contains { $0.ownerID == id }
            details["orphan_scan_seconds"] = Date().timeIntervalSince(orphanStart)
            details["orphan_scan_results"] = orphanScan.entries.count
            let restored = try MaintenanceHistory.restore(receipt, directory: history)
            checks["restores_generated_app_and_data"] = restored.restoredCount == receipt.files.count && UninstallDiscovery.exists(app.url) && UninstallDiscovery.exists(support)
            checks["restored_receipt_persisted"] = MaintenanceHistory.load(directory: history).first?.restoredCount == receipt.files.count
            // Original-path conflicts must never overwrite a newly created file.
            let pkg = root.appendingPathComponent("one.pkg")
            try file(pkg, "package fixture")
            let scan = MaintenanceScans.installers(root: root, progress: ScanProgress())
            details["installer_issues"] = scan.issues.map { $0.path + ": " + $0.message }
            details["installer_results"] = scan.entries.map { $0.url.path }
            details["installer_visited"] = scan.visited
            details["installer_root"] = root.path
            details["installer_root_canonical"] = root.resolvingSymlinksInPath().standardizedFileURL.path
            let simulatedMounted = MaintenanceScans.installers(root: root, progress: ScanProgress(), mountedOverride: [pkg.path])
            checks["mounted_image_state_blocks_removal"] = simulatedMounted.entries.contains { $0.url.path == pkg.path && $0.blocked != nil }
            checks["installer_discovers_pkg"] = scan.entries.contains { $0.url.path == pkg.path }
            checks["installer_does_not_enter_apps"] = !scan.entries.contains { $0.url.path.hasPrefix(app.url.path + "/") }
            var installerPlan = MaintenancePlan(title: "Fixture installer", app: nil, entries: scan.entries.filter { $0.url.path == pkg.path })
            installerPlan.sourceRoots = [root]
            let pkgReceipt = try MaintenanceExecutor.execute(installerPlan, selection: [pkg.path], historyDirectory: history)
            cleanup += pkgReceipt.files.compactMap { $0.trashPath }.map { URL(fileURLWithPath: $0) }
            try file(pkg, "new file must remain")
            let conflict = try MaintenanceHistory.restore(pkgReceipt, directory: history)
            checks["restore_conflict_does_not_overwrite"] = conflict.restoredCount == 0 && (try? String(contentsOf: pkg, encoding: .utf8)) == "new file must remain"
            checks["rejects_trash_path_outside_trash"] = {
                let fake = TrashedEntry(originalPath: root.appendingPathComponent("fake.pkg").path, trashPath: pkg.path, identity: MaintenanceIdentity(pkg)!, kind: .installer, agentLabel: nil)
                do { _ = try MaintenanceHistory.validateRestore(fake); return false } catch { return true }
            }()
            checks["orphan_id_matches_exact_suffix"] = MaintenanceScans.orphanID(id + ".plist") == id && MaintenanceScans.orphanID("com.apple.finder.plist") == nil && MaintenanceScans.orphanID("Documents") == nil
            checks["orphan_protects_installed_parent_and_child_ids"] = MaintenanceScans.isProtected(id + ".helper", installed: [id]) && MaintenanceScans.isProtected(id, installed: [id + ".helper"])
            checks["orphan_path_rejects_arbitrary_project"] = !MaintenanceScans.managedOrphanLocation(root.appendingPathComponent(id))
            // App discovery must include the user's actual external-root apps,
            // without recursively scanning the work disk.
            let externalRoots = FileServices.applicationRoots().filter { $0.deletingLastPathComponent().path == "/Volumes" }
            let rootApps = externalRoots.flatMap { (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
                .filter { $0.pathExtension == "app" && Bundle(url: $0)?.bundleIdentifier != nil }
            checks["external_root_apps_discovered"] = rootApps.allSatisfy { wanted in inventory.contains { $0.url.path == wanted.resolvingSymlinksInPath().standardizedFileURL.path } }
            if let mountFixture = ProcessInfo.processInfo.environment["CHERRY_MOUNTED_FIXTURE"] {
                let mountedRoot = URL(fileURLWithPath: mountFixture)
                let mountedScan = MaintenanceScans.installers(root: mountedRoot, progress: ScanProgress())
                checks["mounted_image_is_blocked"] = mountedScan.entries.contains { $0.name == "mounted.dmg" && $0.blocked != nil }
            }
            if let externalRoot = LocalPaths.current.externalVolumeURL ?? externalRoots.first,
               FileServices.isPlainDirectory(externalRoot) {
                let externalFixture = externalRoot.appendingPathComponent(".CherryFixture-" + nonce)
                try fm.createDirectory(at: externalFixture, withIntermediateDirectories: true)
                cleanup.append(externalFixture)
                let externalPackage = externalFixture.appendingPathComponent("external.pkg")
                try file(externalPackage)
                let externalScan = MaintenanceScans.installers(root: externalFixture, progress: ScanProgress())
                var externalPlan = MaintenancePlan(title: "External fixture", app: nil, entries: externalScan.entries)
                externalPlan.sourceRoots = [externalFixture]
                let externalReceipt = try MaintenanceExecutor.execute(externalPlan, selection: [externalPackage.path], historyDirectory: history)
                cleanup += externalReceipt.files.compactMap { $0.trashPath }.map { URL(fileURLWithPath: $0) }
                checks["external_trash_destination_recorded"] = externalReceipt.files.first?.trashPath != nil && externalReceipt.failures.isEmpty
                let externalRestore = try MaintenanceHistory.restore(externalReceipt, directory: history)
                checks["external_volume_restore_succeeds"] = externalRestore.restoredCount == 1 && UninstallDiscovery.exists(externalPackage)
            }
            checks["receipt_records_completion_and_estimate"] = receipt.state == "completed" && receipt.estimatedBytes != nil
            var interrupted = RemovalReceipt(id: UUID(), date: Date(), title: "interrupted fixture", appID: nil, files: [], failures: [], remaining: [], notes: [])
            interrupted.state = "running"; interrupted.pendingPath = pkg.path; interrupted.plannedPaths = [pkg.path]
            try MaintenanceHistory.save(interrupted, directory: history)
            let recovered = MaintenanceHistory.load(directory: history).first { $0.id == interrupted.id }
            checks["interrupted_receipt_detected_without_repeating_removal"] = recovered?.interrupted == true && recovered?.pendingPath == pkg.path
            checks["interrupted_record_load_preserves_existing_file"] = (try? String(contentsOf: pkg, encoding: .utf8)) == "new file must remain"
            var selective = RemovalReceipt(id: UUID(), date: Date().addingTimeInterval(-3600), title: "selective restore", appID: nil, files: [], failures: [], remaining: [], notes: [])
            let selectiveA = root.appendingPathComponent("restore-a.txt"), selectiveB = root.appendingPathComponent("restore-b.txt")
            try file(selectiveA, "first"); try file(selectiveB, "second")
            selective.state = "running"
            try MaintenanceHistory.moveToTrash(selectiveA, kind: .file, receipt: &selective, directory: history)
            try MaintenanceHistory.moveToTrash(selectiveB, kind: .file, receipt: &selective, directory: history)
            cleanup += selective.files.compactMap { $0.trashPath }.map { URL(fileURLWithPath: $0) }
            let oneRestored = try MaintenanceHistory.restore(selective, directory: history, selectedPaths: [selectiveA.path])
            checks["selective_restore_does_not_restore_other_files"] = oneRestored.restoredCount == 1 && fm.fileExists(atPath: selectiveA.path) && !fm.fileExists(atPath: selectiveB.path)
            let selectiveSummary = try MaintenanceHistory.summaries(directory: history).first { $0.id == selective.id }
            checks["incremental_restore_counts_survive_reload"] = selectiveSummary?.restoredCount == 1 && selectiveSummary?.recoverableCount == 1
            _ = try MaintenanceHistory.restore(oneRestored, directory: history)
            // A large synthetic journal exercises incremental writes and summary paging.
            // No user file is moved by this scale check.
            var scale = RemovalReceipt(id: UUID(), date: Date().addingTimeInterval(-86400), title: "incremental-scale", appID: nil, files: [], failures: [], remaining: [], notes: [])
            scale.state = "running"
            let scaleStart = ProcessInfo.processInfo.systemUptime
            try MaintenanceHistory.save(scale, directory: history)
            let stamp = MaintenanceIdentity(pkg)!
            for index in 0..<2000 {
                scale.files.append(TrashedEntry(originalPath: root.appendingPathComponent("synthetic-\(index)").path, trashPath: nil, identity: stamp, kind: .file, agentLabel: nil))
                try MaintenanceHistory.save(scale, directory: history)
            }
            scale.state = "completed"; try MaintenanceHistory.save(scale, directory: history)
            let summaries = try MaintenanceHistory.summaries(directory: history)
            let summary = summaries.first { $0.id == scale.id }
            checks["large_history_summary_does_not_decode_file_array"] = summary?.files.isEmpty == true && summary?.movedCount == 2000
            let firstPage = try MaintenanceHistory.detail(scale.id, directory: history, limit: 200)
            checks["history_detail_is_paged"] = firstPage?.files.count == 200 && firstPage?.movedCount == 2000
            let all = try MaintenanceHistory.detail(scale.id, directory: history, limit: 3000)
            checks["history_incremental_entries_survive_reload"] = all?.files.count == 2000 && all?.isSummary == false
            details["history_2000_incremental_saves_seconds"] = ProcessInfo.processInfo.systemUptime - scaleStart
            var legacy = RemovalReceipt(id: UUID(), date: Date().addingTimeInterval(-172800), title: "legacy-fixture", appID: nil, files: [], failures: [], remaining: [], notes: [])
            legacy.files = Array(scale.files.prefix(2))
            let legacyPath = history.appendingPathComponent(legacy.id.uuidString + ".json")
            try JSONEncoder().encode(legacy).write(to: legacyPath)
            _ = try MaintenanceHistory.summaries(directory: history)
            checks["legacy_history_migrates_with_rollback_backup"] = try MaintenanceHistory.detail(legacy.id, directory: history)?.files.count == 2 && fm.fileExists(atPath: history.appendingPathComponent("Legacy/" + legacyPath.lastPathComponent).path)
            details["external_root_apps"] = rootApps.count
            details["inventory_apps"] = inventory.count
            details["receipt_files"] = receipt.files.count
            details["history_restore_files"] = restored.restoredCount
            details["physical_footprint_MB"] = Double(mc_physical_footprint()) / 1e6
            if let entry = safePlan.entries.first(where: { $0.kind == .application }) {
                try fm.moveItem(at: app.url, to: root.appendingPathComponent("old-fixture.app"))
                _ = try makeApp(name, id)
                do { try MaintenanceExecutor.validate(entry); checks["app_identity_rejects_replacement"] = false }
                catch { checks["app_identity_rejects_replacement"] = true }
            }
        } catch {
            checks["fixture_flow_completed"] = false
            details["error"] = error.localizedDescription
        }
        return ["checks": checks, "passed": checks.values.filter { $0 }.count, "total": checks.count, "details": details,
                "scope": "Only generated fixture app/data/installers were moved and restored. Actual user apps were discovered read-only."]
    }
}
