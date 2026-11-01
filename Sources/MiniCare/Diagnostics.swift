import MiniCareCore
import Foundation
import AppKit
import CNativeSensors
import Darwin

enum Diagnostics {
    @MainActor
    static func benchmarkScans() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MiniCare-benchmark-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try await Task.detached(priority: .utility) {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                for index in 0..<5000 {
                    try autoreleasepool {
                        let folder = root.appendingPathComponent("batch-\(index / 100)")
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        var data = Data(repeating: UInt8(index % 251), count: 1024 * (1 + index % 5))
                        var value = UInt64(index).littleEndian
                        withUnsafeBytes(of: &value) { data.replaceSubrange(0..<8, with: $0) }
                        try data.write(to: folder.appendingPathComponent("file-\(index).bin"))
                    }
                }
                for index in 0..<64 {
                    try Data(repeating: UInt8(index % 32), count: 262144).write(to: root.appendingPathComponent("duplicate-\(index).bin"))
                }
            }.value
            var reports: [[String: Any]] = []
            for kind in ["space", "duplicates"] {
                var peak = mc_physical_footprint()
                let sampler = Task {
                    while !Task.isCancelled {
                        peak = max(peak, mc_physical_footprint())
                        try? await Task.sleep(for: .milliseconds(20))
                    }
                }
                var before = rusage(), after = rusage()
                getrusage(RUSAGE_SELF, &before)
                let start = Date()
                let summary = try await Task.detached(priority: .utility) { () throws -> [String: Int] in
                    if kind == "space" {
                        let result = FileServices.scan(root)
                        return ["files": result.count, "skipped": result.skipped, "result_files": result.files.count]
                    }
                    let result = try FileAnalysis.duplicates(root, progress: ScanProgress())
                    return ["files": result.visited, "skipped": result.skipped, "groups": result.groups.count]
                }.value
                let elapsed = Date().timeIntervalSince(start)
                getrusage(RUSAGE_SELF, &after)
                sampler.cancel(); await sampler.value
                peak = max(peak, mc_physical_footprint())
                func cpu(_ usage: rusage) -> Double {
                    Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
                }
                reports.append(["scan": kind, "seconds": elapsed, "process_cpu_seconds": cpu(after) - cpu(before), "process_cpu_percent_one_core": (cpu(after) - cpu(before)) / elapsed * 100, "physical_footprint_peak_MB_sampled_20ms": Double(peak) / 1e6, "result": summary])
            }
            let data = try JSONSerialization.data(withJSONObject: ["fixture_files": 5064, "fixture_logical_bytes": 32_137_216, "notes": "Synthetic fixture; includes SwiftUI frontend. Active scans measured separately from resident monitor. Peak sampled every 20ms.", "reports": reports], options: [.prettyPrinted, .sortedKeys])
            if let path = ProcessInfo.processInfo.environment["MINICARE_BENCHMARK_OUTPUT"] { try data.write(to: URL(fileURLWithPath: path)) }
            print(String(decoding: data, as: UTF8.self))
        } catch { print("BENCHMARK_ERROR=\(error.localizedDescription)") }
    }

    static func run() async {
        let sensors = Sensors()
        _ = await sensors.snapshot(forceVolumes: true)
        try? await Task.sleep(for: .seconds(2))
        let sample = await sensors.snapshot()
        let apps = await Task.detached { FileServices.applications() }.value
        let caches = await Task.detached(priority: .utility) { FileServices.cleanupItems() }.value
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("MiniCare-diagnostics-\(UUID().uuidString)")
        var checks: [String: Bool] = [:]
        var fixtureReport: [String: Any] = [:]
        do {
            try FileManager.default.createDirectory(at: fixture.appendingPathComponent("nested"), withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: fixture) }
            try Data(repeating: 65, count: 8192).write(to: fixture.appendingPathComponent("nested/large.bin"))
            try Data(repeating: 66, count: 16).write(to: fixture.appendingPathComponent("small.bin"))
            try FileManager.default.createSymbolicLink(at: fixture.appendingPathComponent("escape"), withDestinationURL: FileServices.home)
            let scan = FileServices.scan(fixture)
            fixtureReport = ["root": fixture.path, "is_directory": FileServices.isPlainDirectory(fixture), "count": scan.count, "skipped": scan.skipped, "files": scan.files.map(\.name), "folders": scan.folders.map(\.name)]
            checks["scan_does_not_follow_symlinks"] = scan.count == 2
            checks["scan_ranks_large_files"] = scan.files.first?.name == "large.bin"
            checks["scan_groups_directories"] = scan.folders.first?.name == "nested"
            try Data(repeating: 65, count: 8192).write(to: fixture.appendingPathComponent("duplicate.bin"))
            try FileManager.default.linkItem(at: fixture.appendingPathComponent("nested/large.bin"), to: fixture.appendingPathComponent("hardlink.bin"))
            var sameEnds = Data(repeating: 67, count: 200000)
            try sameEnds.write(to: fixture.appendingPathComponent("same-ends-a.bin"))
            sameEnds[100000] = 68
            try sameEnds.write(to: fixture.appendingPathComponent("same-ends-b.bin"))
            let duplicateResult = try FileAnalysis.duplicates(fixture, progress: ScanProgress())
            checks["duplicate_full_content_match"] = duplicateResult.groups.count == 1 && duplicateResult.groups.first?.files.count == 2
            checks["duplicate_excludes_hardlinks"] = duplicateResult.groups.flatMap(\.files).filter { $0.identity.inode == FileIdentity(fixture.appendingPathComponent("nested/large.bin"))?.inode }.count == 1
            checks["duplicate_full_hash_rejects_same_ends"] = !duplicateResult.groups.flatMap(\.files).contains { $0.name.hasPrefix("same-ends") }
            if let group = duplicateResult.groups.first, let file = group.files.first {
                do {
                    try FileAnalysis.validateRemoval(file, result: duplicateResult, selected: [file.id], mode: .duplicates)
                    checks["removal_accepts_unchanged_duplicate_with_keeper"] = true
                } catch { checks["removal_accepts_unchanged_duplicate_with_keeper"] = false }
                do {
                    try FileAnalysis.validateRemoval(file, result: duplicateResult, selected: Set(group.files.map(\.id)), mode: .duplicates)
                    checks["removal_rejects_no_keeper"] = false
                } catch { checks["removal_rejects_no_keeper"] = true }
                var outside = duplicateResult
                outside.root = fixture.appendingPathComponent("unrelated")
                do {
                    try FileAnalysis.validateRemoval(file, result: outside, selected: [file.id], mode: .duplicates)
                    checks["removal_rejects_outside_root"] = false
                } catch { checks["removal_rejects_outside_root"] = true }
            }
            if let identity = FileIdentity(fixture.appendingPathComponent("small.bin")) {
                let original = AnalysisFile(url: fixture.appendingPathComponent("small.bin"), identity: identity)
                try Data(repeating: 69, count: 32).write(to: original.url)
                do { _ = try FileAnalysis.digest(original); checks["hash_rejects_changed_files"] = false }
                catch { checks["hash_rejects_changed_files"] = true }
            }
            let oldFile = fixture.appendingPathComponent("duplicate.bin")
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -400 * 86400)], ofItemAtPath: oldFile.path)
            let oldResult = try FileAnalysis.largeOrOld(fixture, mode: .old, minimumBytes: 1, olderThanDays: 365, progress: ScanProgress())
            checks["old_files_uses_modified_date"] = oldResult.files.count == 1 && oldResult.files.first?.name == "duplicate.bin"
            if let file = duplicateResult.groups.first?.files.first {
                do {
                    try FileAnalysis.validateRemoval(file, result: duplicateResult, selected: [file.id], mode: .duplicates)
                    checks["removal_rejects_changed_group_member"] = false
                } catch { checks["removal_rejects_changed_group_member"] = true }
            }
            try Data("invalid image".utf8).write(to: fixture.appendingPathComponent("corrupt.jpg"))
            let image = NSImage(size: NSSize(width: 128, height: 128))
            image.lockFocus()
            NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 128, height: 128).fill()
            NSColor.blue.setFill(); NSBezierPath(ovalIn: NSRect(x: 20, y: 30, width: 70, height: 60)).fill()
            NSColor.red.setFill(); NSRect(x: 80, y: 10, width: 30, height: 30).fill()
            image.unlockFocus()
            if let data = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data), let png = bitmap.representation(using: .png, properties: [:]) {
                try png.write(to: fixture.appendingPathComponent("photo-a.png"))
                try png.write(to: fixture.appendingPathComponent("photo-b.png"))
                let photos = try PhotoAnalysis.scan(fixture, progress: ScanProgress())
                checks["vision_groups_identical_photos"] = photos.groups.count == 1 && photos.groups.first?.files.count == 2
                checks["photo_scan_skips_corrupt_images"] = photos.skipped > 0
            } else { checks["vision_groups_identical_photos"] = false }
        } catch { checks["fixture_created"] = false }
        checks["blocks_home_removal"] = !FileServices.permittedCacheRemoval(FileServices.home)
        checks["blocks_arbitrary_project_removal"] = !FileServices.permittedCacheRemoval(URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
        checks["blocks_system_removal"] = !FileServices.permittedCacheRemoval(URL(fileURLWithPath: "/System"))
        checks["cpu_in_range"] = sample.cpuReady && sample.cpu >= 0 && sample.cpu <= 100
        checks["memory_in_range"] = sample.memoryUsed > 0 && sample.memoryUsed <= sample.memoryTotal
        checks["memory_breakdown_matches_total"] = sample.memory?.used == sample.memoryUsed
        checks["per_core_cpu_valid"] = sample.coreUsage.map { $0.count == ProcessInfo.processInfo.processorCount && $0.allSatisfy { $0 >= 0 && $0 <= 100 } } ?? false
        checks["network_64bit_interfaces_detected"] = !(sample.interfaces ?? []).isEmpty
        checks["network_interface_rates_match_total"] = sample.interfaces.map { abs($0.reduce(0) { $0 + $1.download } - sample.download) < 1 && abs($0.reduce(0) { $0 + $1.upload } - sample.upload) < 1 } ?? false
        checks["thermal_average_matches_readings"] = sample.thermalReadings.map { readings in
            !readings.isEmpty && abs(readings.reduce(0) { $0 + $1.celsius } / Double(readings.count) - (sample.temperature ?? 0)) < 0.001
        } ?? false
        let processSnapshot = await ProcessSampler().sample()
        checks["process_footprints_detected"] = !processSnapshot.groups.isEmpty && processSnapshot.groups.allSatisfy { $0.count > 0 }
        checks["volumes_detected"] = !sample.volumes.isEmpty
        checks["apps_detected"] = !apps.isEmpty
        checks["gpu_in_range"] = sample.gpu.map { $0 >= 0 && $0 <= 100 } ?? false
        checks["m4_temperature_readable"] = sample.temperature.map { $0 > 5 && $0 < 130 } ?? false
        checks["m4_fan_readable"] = sample.fanRPM.map { $0 >= 0 && $0 < 30000 } ?? false
        checks["targeted_rejects_parent_traversal"] = TargetedCleanup.location("../Documents") == nil
        checks["ipc_monitor_readable"] = MonitorIPC.fetch()?.cpuReady == true
        checks["discovered_cache_paths_allowed"] = caches.allSatisfy { FileServices.permittedCacheRemoval($0.url) }
        do {
            try FileServices.trashCacheContents(FileServices.home)
            checks["cache_cleaner_rejects_home"] = false
        } catch { checks["cache_cleaner_rejects_home"] = true }
        let report: [String: Any] = [
            "checks": checks,
            "fixture": fixtureReport,
            "passed": checks.values.allSatisfy { $0 },
            "cpu_percent": sample.cpu,
            "gpu_percent": sample.gpu as Any? ?? NSNull(),
            "cpu_temperature_c": sample.temperature as Any? ?? NSNull(),
            "fan_rpm": sample.fanRPM as Any? ?? NSNull(),
            "memory_used_bytes": sample.memoryUsed,
            "memory_details": sample.memory.map { ["app": $0.app, "wired": $0.wired, "compressed": $0.compressed, "cached": $0.cached, "free": $0.free] } as Any? ?? NSNull(),
            "per_core_cpu_percent": sample.coreUsage as Any? ?? NSNull(),
            "network_interfaces": sample.interfaces?.map { ["name": $0.name, "received_64bit": $0.received, "sent_64bit": $0.sent] as [String: Any] } as Any? ?? NSNull(),
            "processes_readable": processSnapshot.readable,
            "processes_unreadable": processSnapshot.unreadable,
            "swap_used_bytes": sample.swapUsed,
            "network_download_bytes_s": sample.download,
            "network_upload_bytes_s": sample.upload,
            "apps_count": apps.count,
            "caches": caches.map { ["name": $0.name, "path": $0.url.path, "bytes": $0.size] as [String: Any] },
            "external_apps_count": apps.filter { $0.url.path.hasPrefix("/Volumes/") }.count,
            "volumes": sample.volumes.map { v -> [String: Any] in
                let rate = sample.diskRates[v.physicalDisk]
                return ["name": v.name, "physical_disk": v.physicalDisk, "external": v.external,
                        "total": v.total, "free": v.free, "smart": v.smart,
                        "io_available": rate != nil, "read_bytes_s": rate?.read ?? 0, "write_bytes_s": rate?.write ?? 0]
            }
        ]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]), let text = String(data: data, encoding: .utf8) {
            print(text)
            if let path = ProcessInfo.processInfo.environment["MINICARE_DIAGNOSTICS_OUTPUT"] { try? data.write(to: URL(fileURLWithPath: path)) }
        }
    }
}
