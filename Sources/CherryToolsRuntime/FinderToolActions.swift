import AppKit
import Darwin
import CherryToolsCore

@MainActor public enum FinderToolActions {
    public static func handle(_ url: URL) {
        if url.isFileURL { ArchiveCommands.open(url); return }
        if ["cherry-blossom", "cherry-tools"].contains(url.scheme ?? ""), url.host == "tool" {
            let route = url.lastPathComponent
            guard ["ai", "ai-window", "translate", "ocr", "text"].contains(route) else { return }
            BackgroundToolPanels.show(route)
            return
        }
        guard ["cherry-blossom", "cherry-tools"].contains(url.scheme ?? ""), url.host == "finder", let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        let query = components.queryItems ?? []
        guard let command = query.first(where: { $0.name == "command" })?.value, command.utf8.count < 300 else { return }
        let paths = query.filter { $0.name == "path" }.compactMap(\.value).prefix(200).filter { $0.hasPrefix("/") && !$0.contains("\0") }
        let files = paths.map { URL(fileURLWithPath: $0).standardizedFileURL }
        let directory = query.first(where: { $0.name == "directory" })?.value.map { URL(fileURLWithPath: $0).standardizedFileURL }
        let config = FinderToolsConfiguration.load()
        guard config.enabled else { show("请先在效率工具中启用访达菜单。"); return }
        do {
            if command == "action:archive-compress" || command == "action:archive-extract" || command == "action:archive-options" {
                guard config.actions.contains(command == "action:archive-options" ? "archive-compress" : String(command.dropFirst(7))), !files.isEmpty else { return }
                if command == "action:archive-options" { ArchiveCommands.options(files) }
                else if command == "action:archive-compress" { ArchiveCommands.compress(files) }
                else { ArchiveCommands.openMany(files) }
            } else if command.hasPrefix("new-file:") {
                let id = String(command.dropFirst(9))
                guard let type = config.fileTypes.first(where: { $0.id == id }), let directory else { throw FinderToolError("文件类型或当前文件夹不可用。") }
                let templates = ToolsBundle.host.appendingPathComponent("Contents/Resources/Templates")
                Task {
                    do {
                        let output = try await Task.detached(priority: .utility) { try FinderFileOperations.createUntitled(in: directory, type: type, bundledTemplates: templates) }.value
                        FinderInlineRename.reveal(output)
                    } catch { show(error.localizedDescription) }
                }
            } else if command.hasPrefix("app:") {
                let id = String(command.dropFirst(4))
                guard let value = config.applications.first(where: { $0.id == id }), !files.isEmpty else { throw FinderToolError("打开方式已改变，请重新打开右键菜单。") }
                guard FileManager.default.fileExists(atPath: value.path) else { throw FinderToolError("所选应用不在原位置，请在效率工具中更新路径。") }
                let settings = NSWorkspace.OpenConfiguration()
                settings.arguments = value.arguments; settings.environment = value.environment; settings.createsNewApplicationInstance = value.newInstance
                NSWorkspace.shared.open(files, withApplicationAt: URL(fileURLWithPath: value.path), configuration: settings) { _, error in
                    if let error { Task { @MainActor in show(error.localizedDescription) } }
                }
            } else if command.hasPrefix("common-dir:") {
                let id = String(command.dropFirst(11))
                guard let value = config.directories.first(where: { $0.id == id }), FileManager.default.fileExists(atPath: value.path) else { throw FinderToolError("这个常用文件夹当前不可用。") }
                NSWorkspace.shared.open(URL(fileURLWithPath: value.path))
            } else if command == "action:delete-direct" {
                try directDelete(files)
            } else if command == "action:hide" || command == "action:unhide" {
                guard config.actions.contains(String(command.dropFirst(7))) else { return }
                var errors: [String] = []
                for file in files {
                    do {
                        var values = URLResourceValues(); values.isHidden = command == "action:hide"
                        var target = file; try target.setResourceValues(values)
                    } catch { errors.append(file.lastPathComponent + "：" + error.localizedDescription) }
                }
                if !errors.isEmpty { show(errors.joined(separator: "\n")) }
            }
        } catch { show(error.localizedDescription) }
    }
    private static func directDelete(_ files: [URL]) throws {
        guard !files.isEmpty, FinderToolsConfiguration.load().actions.contains("delete-direct") else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let protected = ["/", "/Applications", "/System", "/Library", "/Users", "/Volumes", home, home + "/Library"]
        guard !files.contains(where: { protected.contains($0.path) || $0.path.hasPrefix("/System/") || ($0.path.hasPrefix("/Volumes/") && $0.pathComponents.count <= 3) }) else { throw FinderToolError("不能通过此工具永久删除系统或用户根目录。") }
        var identities: [String: (UInt64, Int32)] = [:]
        for file in files {
            var info = stat(); guard lstat(file.path, &info) == 0 else { throw FinderToolError("文件已不存在，请重新选择。") }
            identities[file.path] = (info.st_ino, info.st_dev)
        }
        let alert = NSAlert(); alert.alertStyle = .critical; alert.messageText = "永久删除 \(files.count) 项？"
        alert.informativeText = "不会移到废纸篓，无法通过 Cherry blossom 恢复。\n\n" + files.prefix(8).map(\.path).joined(separator: "\n")
        alert.addButton(withTitle: "取消"); alert.addButton(withTitle: "永久删除")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        let captured = identities
        Task {
            let failures = await Task.detached(priority: .utility) { () -> [String] in
                var failures: [String] = []
                for file in files {
                    do {
                        var info = stat()
                        guard lstat(file.path, &info) == 0, let old = captured[file.path], info.st_ino == old.0, info.st_dev == old.1 else { throw FinderToolError("确认期间文件发生变化，已跳过。") }
                        try FileManager.default.removeItem(at: file)
                    } catch { failures.append(file.lastPathComponent + "：" + error.localizedDescription) }
                }
                return failures
            }.value
            if !failures.isEmpty { show(failures.joined(separator: "\n")) }
        }
    }
    private static func show(_ text: String) { let alert = NSAlert(); alert.messageText = "Cherry blossom"; alert.informativeText = text; alert.runModal() }
}
