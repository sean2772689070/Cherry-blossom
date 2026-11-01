import Foundation
import CherryToolsCore
import CherryToolsRuntime
import CNativeSensors
import CoreGraphics
import AppKit
import ImageIO

@MainActor enum ToolsDiagnostics {
    static func run() async {
        let data = await Task.detached(priority: .utility) {
            var checks: [String: Bool] = [:]
            var failures: [String: String] = [:]
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("CherryToolsCheck-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                let templates = Bundle.main.resourceURL!.appendingPathComponent("Templates")
                for ext in ["txt", "md", "json", "docx", "xlsx", "pptx"] {
                    let type = FinderFileType(id: ext, name: ext, fileExtension: "." + ext)
                    let path = try FinderFileOperations.create(in: root, type: type, proposedName: "example-" + ext, bundledTemplates: templates)
                    let content = try Data(contentsOf: path)
                    checks["create_\(ext)_real_content"] = ["docx", "xlsx", "pptx"].contains(ext) ? content.starts(with: [0x50,0x4b]) : ext == "json" ? content == Data("{}\n".utf8) : content.isEmpty
                    do { _ = try FinderFileOperations.create(in: root, type: type, proposedName: "example-" + ext, bundledTemplates: templates); checks["refuses_overwrite_\(ext)"] = false }
                    catch { checks["refuses_overwrite_\(ext)"] = true }
                }
                let invalid = FinderFileType(id: "bad", name: "bad", fileExtension: "txt")
                do { _ = try FinderFileOperations.create(in: root, type: invalid, proposedName: "../escape", bundledTemplates: templates); checks["rejects_path_escape"] = false }
                catch { checks["rejects_path_escape"] = true }
                let missing = FinderFileType(id: "missing", name: "missing", fileExtension: "pages")
                do { _ = try FinderFileOperations.create(in: root, type: missing, proposedName: "not-created", bundledTemplates: root); checks["missing_template_does_not_create_shell"] = false }
                catch { checks["missing_template_does_not_create_shell"] = !FileManager.default.fileExists(atPath: root.appendingPathComponent("not-created.pages").path) }
                let source = root.appendingPathComponent("hash.txt"); try Data("abc".utf8).write(to: source)
                checks["sha256_known_vector"] = try FinderFileOperations.sha256(source) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
                let alias = root.appendingPathComponent("alias"); try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: source)
                do { _ = try FinderFileOperations.sha256(alias); checks["hash_refuses_symlink"] = false } catch { checks["hash_refuses_symlink"] = true }
                var accumulator = ScrollAccumulator(); accumulator.add(x: -200, y: 500)
                var x = 0, y = 0, finished = false
                for _ in 0..<2000 { let value = accumulator.tick(elapsed: 1 / 120, duration: 0.145); x += Int(value.0); y += Int(value.1); if !value.2 { finished = true; break } }
                checks["scroll_conserves_impulse_to_rounding"] = abs(x + 200) <= 1 && abs(y - 500) <= 1
                checks["scroll_stops_without_idle_timer"] = finished
                accumulator.add(x: 0, y: 1e12)
                checks["scroll_reservoir_is_bounded"] = accumulator.y <= 2000
                let archiveSource = root.appendingPathComponent("archive-source")
                try FileManager.default.createDirectory(at: archiveSource, withIntermediateDirectories: true)
                try Data(repeating: 42, count: 256000).write(to: archiveSource.appendingPathComponent("payload.bin"))
                try Data("中文文件名与内容".utf8).write(to: archiveSource.appendingPathComponent("中文.txt"))
                for format in ["zip", "7z", "tar", "tar.gz", "tar.xz"] {
                    let archive = root.appendingPathComponent("test." + format)
                    do {
                        try ArchiveTools.compress([archiveSource], output: archive, format: format)
                        let summary = try ArchiveTools.inspect(archive)
                        let output = root.appendingPathComponent("expanded-" + format)
                        try ArchiveTools.extract(archive, destination: output)
                        let restored = try Data(contentsOf: output.appendingPathComponent("archive-source/payload.bin"))
                        checks["archive_roundtrip_\(format)"] = summary.entries == 3 && restored == Data(repeating: 42, count: 256000)
                    } catch { checks["archive_roundtrip_\(format)"] = false; failures[format] = error.localizedDescription }
                }
                for aes in [false, true] {
                    let archive = root.appendingPathComponent(aes ? "aes.zip" : "password.zip")
                    do {
                        try ArchiveTools.compress([archiveSource], output: archive, password: "fixture-only-password", aes: aes)
                        let output = root.appendingPathComponent(aes ? "aes-output" : "password-output")
                        try ArchiveTools.extract(archive, destination: output, password: "fixture-only-password")
                        checks["archive_password_\(aes ? "aes" : "traditional")"] = FileManager.default.fileExists(atPath: output.appendingPathComponent("archive-source/中文.txt").path)
                        do { try ArchiveTools.extract(archive, destination: root.appendingPathComponent("wrong-\(aes)"), password: "wrong"); checks["archive_wrong_password_\(aes)"] = false }
                        catch { checks["archive_wrong_password_\(aes)"] = true }
                    } catch { checks["archive_password_\(aes ? "aes" : "traditional")"] = false; failures[aes ? "aes" : "password"] = error.localizedDescription }
                }
                checks["archive_rejects_parent_and_absolute_paths"] = ["../escape", "/absolute", "C:/outside", "a/../../outside"].allSatisfy { path in do { _ = try ArchiveTools.validatePath(path); return false } catch { return true } }
                if FileManager.default.isExecutableFile(atPath:SevenZipCodec.executable.path) {
                    let encrypted = root.appendingPathComponent("native-encrypted.7z")
                    do {
                        _ = try SevenZipCodec.compress([archiveSource],output:encrypted,format:"7z",password:"fixture-password")
                        let expanded = root.appendingPathComponent("encrypted-expanded")
                        try SevenZipCodec.extract(encrypted,destination:expanded,password:"fixture-password")
                        checks["codec_7z_encrypted_roundtrip"] = try Data(contentsOf:expanded.appendingPathComponent("archive-source/payload.bin")) == Data(repeating:42,count:256000)
                        do { try SevenZipCodec.extract(encrypted,destination:root.appendingPathComponent("bad-password"),password:"wrong");checks["codec_7z_wrong_password_refused"]=false } catch { checks["codec_7z_wrong_password_refused"]=true }
                    } catch { checks["codec_7z_encrypted_roundtrip"]=false;failures["codec-encrypted"]=error.localizedDescription }
                    var random = Data(count:2_500_000)
                    random.withUnsafeMutableBytes { bytes in arc4random_buf(bytes.baseAddress!,bytes.count) }
                    let randomFile=root.appendingPathComponent("random.bin");try random.write(to:randomFile)
                    for format in ["7z","zip"] {
                        do {
                            let output=root.appendingPathComponent("split."+format)
                            let first=try SevenZipCodec.compress([randomFile],output:output,format:format,password:"fixture-password",volumeMB:1)
                            let expanded=root.appendingPathComponent("split-out-"+format)
                            try SevenZipCodec.extract(first,destination:expanded,password:"fixture-password")
                            checks["codec_split_\(format)_encrypted_roundtrip"]=try Data(contentsOf:expanded.appendingPathComponent("random.bin"))==random
                            try FileManager.default.removeItem(at:URL(fileURLWithPath:output.path+".002"))
                            do { try SevenZipCodec.extract(first,destination:root.appendingPathComponent("missing-"+format),password:"fixture-password");checks["codec_split_\(format)_missing_volume_refused"]=false } catch { checks["codec_split_\(format)_missing_volume_refused"]=true }
                        } catch { checks["codec_split_\(format)_encrypted_roundtrip"]=false;failures["split-"+format]=error.localizedDescription }
                    }
                    do {
                        let metadataSource = root.appendingPathComponent("metadata-fixture")
                        try FileManager.default.createDirectory(at: metadataSource, withIntermediateDirectories: false)
                        try Data("keep metadata".utf8).write(to: metadataSource.appendingPathComponent(".DS_Store"))
                        let archive = root.appendingPathComponent("metadata.7z"), output = root.appendingPathComponent("metadata-output")
                        _ = try SevenZipCodec.compress([metadataSource], output: archive, format: "7z", password: nil, excludeMacMetadata: false)
                        try SevenZipCodec.extract(archive, destination: output, password: nil)
                        checks["codec_respects_keep_mac_metadata"] = FileManager.default.fileExists(atPath: output.appendingPathComponent("metadata-fixture/.DS_Store").path)
                        let traditional = root.appendingPathComponent("traditional-split.zip")
                        let first = try SevenZipCodec.compress([randomFile], output: traditional, format: "zip", password: "fixture-password", volumeMB: 1, aes: false)
                        let listing = try SevenZipCodec.run(["l", "-slt", "--", first.path], password: "fixture-password")
                        checks["codec_respects_traditional_zip_option"] = listing.contains("ZipCrypto")
                    } catch { checks["codec_option_parity"] = false; failures["codec-options"] = error.localizedDescription }
                    if let fixtureRoot=ProcessInfo.processInfo.environment["CHERRY_RAR_FIXTURES"] {
                        for name in ["test_read_format_rar5_stored.rar","test_read_format_rar5_multiarchive.part01.rar"] {
                            do { let output=root.appendingPathComponent(name+"-expanded");try SevenZipCodec.extract(URL(fileURLWithPath:fixtureRoot).appendingPathComponent(name),destination:output,password:nil);checks["codec_"+name]=true }
                            catch { checks["codec_"+name]=false;failures[name]=error.localizedDescription }
                        }
                    }
                }
                let links = root.appendingPathComponent("links"); try FileManager.default.createDirectory(at: links, withIntermediateDirectories: false)
                try Data("fixture".utf8).write(to: links.appendingPathComponent("file"))
                try FileManager.default.createSymbolicLink(atPath: links.appendingPathComponent("alias").path, withDestinationPath: "file")
                let safeArchive = root.appendingPathComponent("links.tar"), safeOutput = root.appendingPathComponent("links-out")
                try ArchiveTools.compress([links], output: safeArchive, format: "tar"); try ArchiveTools.extract(safeArchive, destination: safeOutput)
                checks["archive_preserves_internal_symlink"] = try FileManager.default.destinationOfSymbolicLink(atPath: safeOutput.appendingPathComponent("links/alias").path) == "file"
                try FileManager.default.createSymbolicLink(atPath: links.appendingPathComponent("outside").path, withDestinationPath: "../../escape")
                let unsafeArchive = root.appendingPathComponent("unsafe.tar"), unsafeOutput = root.appendingPathComponent("unsafe-out")
                try ArchiveTools.compress([links], output: unsafeArchive, format: "tar")
                do { try ArchiveTools.extract(unsafeArchive, destination: unsafeOutput); checks["archive_rejects_external_symlink"] = false }
                catch { checks["archive_rejects_external_symlink"] = !FileManager.default.fileExists(atPath: unsafeOutput.path) }
                checks["archive_cleans_failed_extraction"] = try FileManager.default.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.hasPrefix(".CherryExtract-") }
                let recoveryHistory = root.resolvingSymlinksInPath().appendingPathComponent("workspace-journal")
                let workspace = root.resolvingSymlinksInPath().appendingPathComponent(".CherryExtract-" + UUID().uuidString)
                try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
                let tracked = try ArchiveRecovery.track(workspace, directory: recoveryHistory)
                let journal = recoveryHistory.appendingPathComponent(tracked.id.uuidString + ".json")
                checks["archive_workspace_identity_recorded"] = FileManager.default.fileExists(atPath: journal.path)
                checks["archive_live_workspace_not_reported_as_interrupted"] = ArchiveRecovery.pending(directory: recoveryHistory).isEmpty
                var recordData = try JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as! [String: Any]
                recordData["pid"] = 2000000; recordData["created"] = Date().addingTimeInterval(-120).timeIntervalSinceReferenceDate
                try JSONSerialization.data(withJSONObject: recordData).write(to: journal, options: .atomic)
                checks["archive_dead_owner_detected_without_deleting_workspace"] = ArchiveRecovery.pending(directory: recoveryHistory).count == 1 && FileManager.default.fileExists(atPath: workspace.path)
                recordData["inode"] = tracked.inode + 1
                let changedData = try JSONSerialization.data(withJSONObject: recordData)
                try changedData.write(to: journal, options: .atomic)
                let altered = try JSONDecoder().decode(ArchiveRecovery.Record.self, from: changedData)
                do { try ArchiveRecovery.discard(altered, directory: recoveryHistory); checks["archive_cleanup_rejects_replaced_identity"] = false }
                catch { checks["archive_cleanup_rejects_replaced_identity"] = FileManager.default.fileExists(atPath: workspace.path) }
                try FileManager.default.removeItem(at: workspace)
                ArchiveRecovery.finish(tracked, directory: recoveryHistory)
                checks["archive_finished_workspace_journal_removed"] = !FileManager.default.fileExists(atPath: journal.path)
                let imported = try FinderToolsImporter.importRClick()
                checks["imports_existing_menu_structure"] = !imported.menu.isEmpty && imported.applications.contains { $0.name == "Terminal" }
                checks["imports_six_required_file_types"] = Set(imported.fileTypes.map { $0.fileExtension.lowercased() }) == Set([".txt", ".md", ".json", ".docx", ".pptx", ".xlsx"])
                checks["import_does_not_enable_before_verification"] = !imported.enabled
            } catch { checks["fixture_complete"] = false }
            return try? JSONSerialization.data(withJSONObject: ["checks": checks, "failures": failures, "passed": checks.values.filter { $0 }.count, "total": checks.count], options: [.prettyPrinted, .sortedKeys])
        }.value
        if let data {
            if let output = ProcessInfo.processInfo.environment["CHERRY_TOOLS_DIAGNOSTICS_OUTPUT"] { try? data.write(to: URL(fileURLWithPath: output)) }
            print(String(decoding: data, as: UTF8.self))
        }
    }
}
