import Foundation
import CSQLite
import CherryToolsCore

/// Imports metadata only; all database connections are read-only and finalized.
enum FinderToolsImporter {
    static func importRClick() throws -> FinderToolsConfiguration {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let original = home.appendingPathComponent("Library/Group Containers/group.cn.wflixu.RClick")
        let backup = home.appendingPathComponent("Library/Application Support/MiniCare/Backups/tool-integration-20261028/RClick-accepted/group.cn.wflixu.RClick")
        let root = FileManager.default.fileExists(atPath: original.appendingPathComponent("RClickDatabase.sqlite").path) ? original : backup
        var database: OpaquePointer?
        guard sqlite3_open_v2(root.appendingPathComponent("RClickDatabase.sqlite").path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let database else {
            if database != nil { sqlite3_close(database) }
            throw FinderToolError("无法读取 RClick 设置；原设置未修改。")
        }
        defer { sqlite3_close(database) }
        func rows(_ sql: String) throws -> [[String: String]] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw FinderToolError("RClick 数据库结构与当前迁移器不匹配。") }
            defer { sqlite3_finalize(statement) }
            var result: [[String: String]] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard result.count < 512 else { throw FinderToolError("导入项目过多，请先在原软件精简菜单。") }
                var row: [String: String] = [:]
                for index in 0..<sqlite3_column_count(statement) {
                    if let key = sqlite3_column_name(statement, index), let value = sqlite3_column_text(statement, index) { row[String(cString: key)] = String(cString: value) }
                }
                result.append(row)
            }
            return result
        }
        var value = FinderToolsConfiguration()
        for row in try rows("SELECT ZID,ZNAME,ZFILEEXTENSION,ZTEMPLATEPATH,ZOPENAPPPATH FROM ZNEWFILETYPEENTITY WHERE ZISENABLED=1 ORDER BY ZSORTORDER") {
            guard let id = row["ZID"], let name = row["ZNAME"], let ext = row["ZFILEEXTENSION"] else { continue }
            if [".pages", ".key", ".numbers"].contains(ext.lowercased()) { continue }
            value.fileTypes.append(FinderFileType(id: id, name: name, fileExtension: ext, templatePath: row["ZTEMPLATEPATH"], openAppPath: row["ZOPENAPPPATH"]))
        }
        for row in try rows("SELECT ZID,ZITEMNAME,ZURLSTRING,ZARGUMENTSDATA,ZENVIRONMENTDATA,ZOPENSNEWINSTANCE FROM ZAPPENTITY WHERE ZISENABLED=1 ORDER BY ZSORTORDER") {
            guard let id = row["ZID"], let name = row["ZITEMNAME"], let path = row["ZURLSTRING"] else { continue }
            let args = row["ZARGUMENTSDATA"].flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
            let env = row["ZENVIRONMENTDATA"].flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
            value.applications.append(FinderOpenApp(id: id, name: name, path: path, arguments: args, environment: env, newInstance: row["ZOPENSNEWINSTANCE"] == "1"))
        }
        for row in try rows("SELECT ZID,ZNAME,ZPATHSTRING FROM ZCOMMONDIRENTITY WHERE ZISENABLED=1 ORDER BY ZSORTORDER") {
            guard let id = row["ZID"], let name = row["ZNAME"], let path = row["ZPATHSTRING"] else { continue }
            value.directories.append(FinderDirectory(id: id, name: name, path: path))
        }
        value.actions = try rows("SELECT ZID FROM ZACTIONENTITY WHERE ZISENABLED=1 ORDER BY ZSORTORDER").compactMap { $0["ZID"] }
        let menu = try ToolConfigurationFile.read(root.appendingPathComponent("custom_menu.json"))
        value.menu = try JSONDecoder().decode([FinderMenuNode].self, from: menu)
        // Duplicate menu nodes and items missing from the custom layout remain
        // editable in settings; the imported right-click order stays exact.
        return value
    }
}
