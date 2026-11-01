import AppKit
import UniformTypeIdentifiers
import CoreServices
import CherryToolsCore
import CherryToolsRuntime

@MainActor enum ArchiveAssociations {
    static func restorePrevious() throws -> Int {
        let backup = CompanionSettings.fileURL.deletingLastPathComponent().appendingPathComponent("ArchiveAssociations/previous.json")
        let previous = try JSONDecoder().decode([String: String].self, from: ToolConfigurationFile.read(backup))
        var count = 0, failures: [String] = []
        for (ext, path) in previous {
            guard let type = UTType(filenameExtension: ext) else { continue }
            guard !path.isEmpty, let id = Bundle(url: URL(fileURLWithPath: path))?.bundleIdentifier else { failures.append(".\(ext)：原应用不可用"); continue }
            let current = LSCopyDefaultRoleHandlerForContentType(type.identifier as CFString, .all)?.takeRetainedValue() as String?
            guard current?.lowercased() == "local.sean.minicare.tools" else { continue }
            if LSSetDefaultRoleHandlerForContentType(type.identifier as CFString, .all, id as CFString) == noErr { count += 1 }
            else { failures.append(".\(ext)：系统拒绝恢复") }
        }
        guard failures.isEmpty else { throw FinderToolError("已恢复 \(count) 项，其余保留：\n" + failures.joined(separator: "\n")) }
        return count
    }
    static func migrate() async throws -> [String] {
        let directory = CompanionSettings.fileURL.deletingLastPathComponent().appendingPathComponent("ArchiveAssociations")
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let backup = directory.appendingPathComponent("previous.json")
        var previous = ((try? ToolConfigurationFile.read(backup)).flatMap { try? JSONDecoder().decode([String:String].self,from:$0) }) ?? [:]
        for scheme in ["cherry-tools","cherry-blossom"] {
            let result=LSSetDefaultHandlerForURLScheme(scheme as CFString,"local.sean.MiniCare.tools" as CFString)
            guard result == noErr else { throw FinderToolError("无法登记后台工具入口。") }
        }
        var changed: [String] = [], seen: Set<String> = []
        for ext in ArchiveCommands.extensions.sorted() {
            guard let type=UTType(filenameExtension:ext), seen.insert(type.identifier).inserted else { continue }
            let probe=directory.appendingPathComponent("probe."+ext)
            FileManager.default.createFile(atPath:probe.path,contents:Data())
            defer { try? FileManager.default.removeItem(at:probe) }
            let old=NSWorkspace.shared.urlForApplication(toOpen:probe)
            if !["zip","7z","rar","001"].contains(ext), old?.lastPathComponent != "Keka.app" { continue }
            if previous[ext] == nil { previous[ext] = old?.path ?? "" }
            try JSONEncoder().encode(previous).write(to:backup,options:.atomic)
            try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:backup.path)
            let result = LSSetDefaultRoleHandlerForContentType(type.identifier as CFString, .all, "local.sean.MiniCare.tools" as CFString)
            guard result == noErr else { throw FinderToolError("无法更改 .\(ext) 默认打开方式（\(result)）。") }
            for _ in 0..<10 {
                let handler=LSCopyDefaultRoleHandlerForContentType(type.identifier as CFString,.all)?.takeRetainedValue() as String?
                if handler?.lowercased() == "local.sean.minicare.tools" { break }
                try await Task.sleep(for:.milliseconds(100))
            }
            let handler=LSCopyDefaultRoleHandlerForContentType(type.identifier as CFString,.all)?.takeRetainedValue() as String?
            guard handler?.lowercased() == "local.sean.minicare.tools" else { throw FinderToolError("系统尚未将 .\(ext) 的打开方式交给后台工具。") }
            changed.append(ext)
        }
        return changed
    }
}
