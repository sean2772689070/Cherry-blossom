import Foundation
import Security
import MiniCareCore

/// On-demand, bounded discovery. No service-file index lives in the monitor.
enum UninstallDiscovery {
    static var fm: FileManager { FileManager.default }
    static let supportRoots = ["Library/Caches", "Library/Logs", "Library/Preferences", "Library/Saved Application State", "Library/Application Support", "Library/Containers", "Library/HTTPStorages", "Library/WebKit", "Library/Application Scripts"]
    static func validID(_ value: String) -> Bool {
        value.contains(".") && value.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{2,200}$"#, options: .regularExpression) != nil
    }
    static func safeName(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.contains("/") && !value.contains(":") && !["Library", "Application Support", "Containers", "Applications", "Caches", "Logs", "Preferences", "Google", "Microsoft", "Adobe", "JetBrains", "Tencent", "Electron", "Data", "Shared", "User Data", "Temp"].contains(value)
    }
    static func exists(_ url: URL) -> Bool { MaintenanceIdentity(url) != nil }
    static func dictionary(_ url: URL) -> [String: Any]? {
        guard let identity = MaintenanceIdentity(url), !identity.isLink, identity.bytes < 4_000_000,
              let data = try? Data(contentsOf: url), MaintenanceIdentity(url) == identity else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
    static func entitlements(_ url: URL) -> [String: Any]? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let data = information as? [String: Any] else { return nil }
        return data[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:]
    }
    static func groups(_ url: URL) -> Set<String> {
        let values = entitlements(url)?["com.apple.security.application-groups"] as? [String] ?? []
        return Set(values.filter { validID($0) })
    }
    struct IdentifierEvidence {
        var ids: Set<String>
        var complete: Bool
        var bundles: [URL] = []
    }
    struct OwnershipEvidence {
        let identifiers: Set<String>
        let shared: Set<String>
        let complete: Bool
        let ownBundles: [URL]
        let otherBundles: [URL]
        func reason(for id: String) -> String? {
            if !complete { return "应用归属证据不完整，保留关联数据。" }
            return shared.contains(id) ? "其他应用或嵌入组件也使用标识 \(id)，保留共享数据。" : nil
        }
    }
    static func ownershipEvidence(_ app: InstalledApp, inventory: [InstalledApp], issues: [MaintenanceIssue] = []) -> OwnershipEvidence {
        let own = identifierEvidence(app)
        let others = inventory.filter { $0.url.path != app.url.path }.map(identifierEvidence)
        let shared = others.reduce(into: Set<String>()) { $0.formUnion($1.ids) }.intersection(own.ids)
        return OwnershipEvidence(identifiers: own.ids, shared: shared, complete: issues.isEmpty && own.complete && others.allSatisfy(\.complete), ownBundles: own.bundles, otherBundles: others.flatMap(\.bundles))
    }
    static func identifiers(_ app: InstalledApp) -> Set<String> { identifierEvidence(app).ids }
    static func identifierEvidence(_ app: InstalledApp) -> IdentifierEvidence {
        var ids: Set<String> = [app.bundleID]
        var bundles = [app.url]
        let contents = app.url.appendingPathComponent("Contents")
        var complete = true
        guard let walker = fm.enumerator(at: contents, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles], errorHandler: { _, _ in complete = false; return true }) else { return IdentifierEvidence(ids: ids, complete: false) }
        var visited = 0
        for case let child as URL in walker {
            if Task.isCancelled { complete = false; break }
            visited += 1
            if visited > 6000 { complete = false; break }
            guard let stamp = MaintenanceIdentity(child) else { complete = false; continue }
            if stamp.isLink { walker.skipDescendants(); continue }
            if child.pathComponents.count - contents.pathComponents.count > 16, stamp.mode & 0o170000 == 0o040000 {
                complete = false; walker.skipDescendants(); continue
            }
            if ["app", "appex", "xpc"].contains(child.pathExtension.lowercased()), let id = Bundle(url: child)?.bundleIdentifier, validID(id) {
                // Embedded tools are part of this bundle. Their identifiers may be
                // independent of the parent's reverse-DNS namespace.
                ids.insert(id)
                bundles.append(child)
            }
        }
        return IdentifierEvidence(ids: ids, complete: complete, bundles: bundles)
    }
    static func names(_ app: InstalledApp) -> Set<String> {
        let bundle = Bundle(url: app.url)
        return Set([app.name, app.url.deletingPathExtension().lastPathComponent,
                    bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String,
                    bundle?.object(forInfoDictionaryKey: "CFBundleExecutable") as? String]
            .compactMap { $0 }.filter(safeName))
    }
    static func byteSize(_ url: URL, stamp: MaintenanceIdentity) -> (Int64, Int) {
        if stamp.isLink { return (stamp.bytes, 0) }
        if stamp.mode & 0o170000 == 0o040000 {
            let result = FileServices.scan(url, includeDetails: false)
            return (result.total, result.skipped)
        }
        return (stamp.bytes, 0)
    }
    static func prepare(_ app: InstalledApp, inventory: [InstalledApp], measure: Bool = true, inventoryIssues: [MaintenanceIssue] = []) -> MaintenancePlan {
        var plan = MaintenancePlan(title: "卸载 \(app.name)", app: AppFingerprint(app), entries: [])
        guard let fingerprint = plan.app, validID(app.bundleID), !app.bundleID.hasPrefix("com.apple."),
              !app.bundleID.hasPrefix("local.sean.MiniCare"), FileServices.isDiscoverableApplication(app.url),
              !fingerprint.identity.isLink else {
            plan.issues.append(MaintenanceIssue(path: app.url.path, message: "此应用受保护、路径已变化，或不在应用搜索位置中。")); return plan
        }
        let ownership = ownershipEvidence(app, inventory: inventory, issues: inventoryIssues)
        let ids = ownership.identifiers
        let others = inventory.filter { $0.url.path != app.url.path }
        let duplicates = others.filter { $0.bundleID == app.bundleID }
        let otherNames = Set(others.flatMap { names($0) })
        let ownershipUnknown = !ownership.complete
        plan.issues += inventoryIssues
        if ownershipUnknown { plan.issues.append(MaintenanceIssue(path: app.url.path, message: "应用或嵌入组件清单不完整，关联数据保留以免影响其他软件。")) }
        func identifierReason(_ id: String) -> String? {
            ownership.reason(for: id)
        }
        var seen = Set<String>()
        func add(_ raw: URL, _ kind: MaintenanceKind, _ evidence: String, selected: Bool = true, blocked: String? = nil, label: String? = nil, allowMigration: Bool = false) {
            if Task.isCancelled { plan.cancelled = true; return }
            let source = raw.standardizedFileURL
            guard let sourceIdentity = MaintenanceIdentity(source) else { return }
            let resolved = source.resolvingSymlinksInPath().standardizedFileURL
            if resolved.path != source.path {
                // Only the already-established per-user storage migration is
                // followed. Arbitrary symlinks are reported, never chased.
                let relative = source.path.hasPrefix(FileServices.home.path + "/") ? String(source.path.dropFirst(FileServices.home.path.count + 1)) : ""
                let expected = LocalPaths.current.migrationURL(for: relative)
                guard allowMigration, !relative.isEmpty, resolved.path == expected?.path, let targetIdentity = MaintenanceIdentity(resolved), !targetIdentity.isLink else {
                    plan.issues.append(MaintenanceIssue(path: source.path, message: "链接指向 \(resolved.path)，需核实归属；未自动选择。")); return
                }
                append(resolved, targetIdentity, kind, evidence + "；已知外接盘迁移", selected, blocked, label, nil)
                if sourceIdentity.isLink {
                    append(source, sourceIdentity, .link, "与上述迁移数据配套的符号链接", selected, blocked, nil, resolved.path)
                }
            } else { append(source, sourceIdentity, kind, evidence, selected, blocked, label, nil) }
        }
        func append(_ url: URL, _ stamp: MaintenanceIdentity, _ kind: MaintenanceKind, _ evidence: String, _ selected: Bool, _ blocked: String?, _ label: String?, _ link: String?) {
            guard seen.insert(url.path).inserted else { return }
            let size = measure ? byteSize(url, stamp: stamp) : (0, 0)
            var reason = blocked ?? (kind == .application ? nil : ownershipUnknown ? "应用归属证据不完整，保留关联数据。" : nil)
            if !fm.isWritableFile(atPath: url.deletingLastPathComponent().path) { reason = reason ?? "需要额外文件权限或原厂卸载器；当前无法移到废纸篓。" }
            if size.1 > 0 { plan.issues.append(MaintenanceIssue(path: url.path, message: "\(size.1) 项无法读取，容量与关联扫描不完整；请检查完全磁盘访问权限。")) }
            plan.entries.append(MaintenanceEntry(url: url, kind: kind, bytes: size.0, identity: stamp, evidence: evidence,
                defaultSelected: selected && reason == nil, blocked: reason, agentLabel: label, originalLinkTarget: link))
        }
        add(app.url, .application, "所选应用 · \(app.bundleID)")
        let duplicateReason = duplicates.isEmpty ? nil : "另有 \(duplicates.count) 个同标识安装副本，共用此数据；为保留副本而保留。"
        let identifierRules: [(String, MaintenanceKind, String)] = [
            ("Library/Caches", .cache, ""), ("Library/Logs", .cache, ""), ("Library/Preferences", .preference, ".plist"),
            ("Library/Saved Application State", .preference, ".savedState"), ("Library/Application Support", .support, ""),
            ("Library/Containers", .container, ""), ("Library/HTTPStorages", .cache, ""),
            ("Library/WebKit", .cache, ""), ("Library/Application Scripts", .support, "")]
        for id in ids.sorted() {
            for (folder, kind, suffix) in identifierRules {
                add(FileServices.home.appendingPathComponent(folder).appendingPathComponent(id + suffix), kind, "与应用标识 \(id) 精确匹配", blocked: identifierReason(id) ?? duplicateReason, allowMigration: true)
            }
            for suffix in [".ShipIt", ".binarycookies", ".binarycookies-shm", ".binarycookies-wal"] {
                let folder = suffix == ".ShipIt" ? "Library/Caches" : "Library/HTTPStorages"
                add(FileServices.home.appendingPathComponent(folder).appendingPathComponent(id + suffix), .cache, "应用标识对应的更新或网络数据", blocked: identifierReason(id) ?? duplicateReason, allowMigration: true)
            }
        }
        let byHostRoot = FileServices.home.appendingPathComponent("Library/Preferences/ByHost")
        if let hostFiles = try? fm.contentsOfDirectory(at: byHostRoot, includingPropertiesForKeys: nil) {
            for file in hostFiles where file.pathExtension == "plist" {
                if let id = ids.first(where: { file.lastPathComponent.hasPrefix($0 + ".") }) {
                    let suffix = String(file.deletingPathExtension().lastPathComponent.dropFirst(id.count + 1))
                    guard UUID(uuidString: suffix) != nil else { continue }
                    add(file, .preference, "主机专用偏好与应用标识 \(id) 精确匹配", blocked: identifierReason(id) ?? duplicateReason)
                }
            }
        }
        for id in ids {
            for (folder, kind, suffix) in [("/Library/Preferences", MaintenanceKind.preference, ".plist"), ("/Library/Application Support", .support, ""), ("/Library/Caches", .cache, ""), ("/Library/Logs", .cache, "")] {
                add(URL(fileURLWithPath: folder).appendingPathComponent(id + suffix), kind, "系统范围中与应用标识 \(id) 精确匹配的数据", blocked: identifierReason(id) ?? duplicateReason)
            }
        }
        for name in names(app).sorted() {
            let shared = otherNames.contains(name) ? "其他已安装应用使用同名数据目录，保留以免影响它们。" : identifierReason(app.bundleID) ?? duplicateReason
            for (folder, kind) in [("Library/Application Support", MaintenanceKind.support), ("Library/Caches", .cache), ("Library/Logs", .cache)] {
                add(FileServices.home.appendingPathComponent(folder).appendingPathComponent(name), kind, "与应用包名称 \(name) 精确匹配", blocked: shared, allowMigration: true)
            }
        }
        // Explicit per-product subdirectories: never remove the parent vendor directory.
        let productFolders: [String: [String]] = [
            "com.google.Chrome": ["Google/Chrome"], "com.brave.Browser": ["BraveSoftware/Brave-Browser"],
            "com.microsoft.edgemac": ["Microsoft Edge"], "com.microsoft.VSCode": ["Code"],
            "com.tdesktop.Telegram": ["Telegram Desktop"], "com.valvesoftware.steam": ["Steam"],
            "com.tencent.xinWeChat": ["WeChat"], "com.tencent.qq": ["QQ"]]
        for name in productFolders[app.bundleID] ?? [] {
            add(FileServices.home.appendingPathComponent("Library/Application Support").appendingPathComponent(name), .support, "\(app.bundleID) 的已知专用数据目录", blocked: identifierReason(app.bundleID) ?? duplicateReason, allowMigration: true)
        }
        let groupIDs = ownership.ownBundles.reduce(into: Set<String>()) { $0.formUnion(groups($1)) }
        var otherGroups = Set<String>()
        var groupEvidenceIncomplete = false
        if !groupIDs.isEmpty {
            for other in ownership.otherBundles {
                if Task.isCancelled { plan.cancelled = true; break }
                if let values = entitlements(other) {
                    otherGroups.formUnion((values["com.apple.security.application-groups"] as? [String] ?? []).filter(validID))
                } else { groupEvidenceIncomplete = true }
            }
        }
        for group in groupIDs.sorted() {
            let reason = groupEvidenceIncomplete ? "部分应用的共享容器声明无法读取，保留此容器。" : otherGroups.contains(group) ? "其他已安装应用的签名声明使用该共享容器，必须保留。" : duplicateReason
            add(FileServices.home.appendingPathComponent("Library/Group Containers").appendingPathComponent(group), .group, "应用签名的 application-groups 声明：\(group)", blocked: reason, allowMigration: true)
        }
        // UUID containers are keyed by metadata rather than guessed folder names.
        let containerRoot = FileServices.home.appendingPathComponent("Library/Containers")
        if let children = try? fm.contentsOfDirectory(at: containerRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for child in children {
                if Task.isCancelled { plan.cancelled = true; break }
                if let metadata = dictionary(child.appendingPathComponent(".com.apple.containermanagerd.metadata.plist")), let id = metadata["MCMMetadataIdentifier"] as? String, ids.contains(id) {
                    add(child, .container, "容器元数据对应 \(id)", blocked: identifierReason(id) ?? duplicateReason, allowMigration: true)
                }
            }
        } else { plan.issues.append(MaintenanceIssue(path: containerRoot.path, message: "无法列出容器，需检查完全磁盘访问权限。")) }
        let beforeServices = plan.entries
        for root in [FileServices.home.appendingPathComponent("Library/LaunchAgents"), StartupService.disabledRoot, URL(fileURLWithPath: "/Library/LaunchAgents"), URL(fileURLWithPath: "/Library/LaunchDaemons")] {
            guard exists(root) else { continue }
            guard let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
                plan.issues.append(MaintenanceIssue(path: root.path, message: "无法读取启动服务目录。")); continue
            }
            for child in children where child.pathExtension == "plist" {
                if Task.isCancelled { plan.cancelled = true; break }
                guard let values = dictionary(child) else { continue }
                let label = values["Label"] as? String ?? ""
                let program = values["Program"] as? String ?? (values["ProgramArguments"] as? [String])?.first ?? ""
                let insideApp = program.hasPrefix(app.url.path + "/")
                let insideSupport = beforeServices.contains { $0.kind == .support && $0.blocked == nil && program.hasPrefix($0.url.path + "/") }
                guard ids.contains(label) || ids.contains(where: { label.hasPrefix($0 + ".") }) || insideApp || insideSupport else { continue }
                let user = root.path.hasPrefix(FileServices.home.path + "/")
                let uncertain = !insideApp && !insideSupport && !ids.contains(label)
                let serviceReason = !user ? "系统级服务：请使用原厂卸载器或管理员处理，完成后重新扫描。" : uncertain ? "标识前缀相关，但无法确认程序独占归属；请核实后使用原厂流程。" : identifierReason(label) ?? duplicateReason
                add(child, user ? .agent : .service, insideApp || insideSupport ? "启动程序位于该应用或独占数据目录" : "启动项标识与应用标识匹配", blocked: serviceReason, label: user && root.path == StartupService.userRoot.path ? label : nil)
                if !user, !program.isEmpty, program.hasPrefix("/Library/PrivilegedHelperTools/"), URL(fileURLWithPath: program).deletingLastPathComponent().path == "/Library/PrivilegedHelperTools" {
                    add(URL(fileURLWithPath: program), .service, "上述服务配置明确引用此权限助手", blocked: "权限助手由系统管理，需原厂卸载器或管理员处理。")
                }
            }
        }
        let vendorUninstallers = [app.url.appendingPathComponent("Contents/Resources/uninstall.sh"), app.url.appendingPathComponent("Contents/Resources/uninstall")].filter(exists)
        for url in vendorUninstallers { plan.issues.append(MaintenanceIssue(path: url.path, message: "发现原厂卸载工具。涉及系统组件时请优先使用原厂流程；不会自动运行脚本。")) }
        if exists(app.url.appendingPathComponent("Contents/Library/SystemExtensions")) || exists(app.url.appendingPathComponent("Contents/Library/Extensions")) {
            plan.issues.append(MaintenanceIssue(path: app.url.path, message: "包含系统/驱动扩展，需在原应用中停用或使用原厂卸载器，然后重新扫描。"))
        }
        let systemPrerequisite = plan.entries.contains { $0.kind == .service } || plan.issues.contains { $0.message.contains("系统/驱动扩展") }
        if systemPrerequisite {
            for index in plan.entries.indices where plan.entries[index].blocked == nil {
                plan.entries[index].blocked = "先完成系统组件的原厂卸载流程，再重新扫描；保留应用和数据供原厂工具使用。"
                plan.entries[index].defaultSelected = false
            }
        }
        // Drop child paths when an exclusive, selectable parent is already included.
        let all = plan.entries
        plan.entries.removeAll { entry in
            entry.kind != .link && all.contains { parent in parent.id != entry.id && parent.blocked == nil && !parent.identity.isLink && entry.url.path.hasPrefix(parent.url.path + "/") }
        }
        return plan
    }
    static func duplicateGroups(_ apps: [InstalledApp]) -> [DuplicateAppGroup] {
        Dictionary(grouping: apps, by: \.bundleID).filter { $0.value.count > 1 }.map { key, values in
            DuplicateAppGroup(bundleID: key, apps: values.sorted { $0.version.compare($1.version, options: .numeric) == .orderedDescending })
        }.sorted { ($0.apps.first?.name ?? "") < ($1.apps.first?.name ?? "") }
    }
}
