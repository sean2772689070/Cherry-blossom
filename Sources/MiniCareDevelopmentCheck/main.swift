import Foundation
import MiniCareDevelopment

// Short-lived checker or explicitly requested queue worker. No AppKit/SwiftUI
// and no persistent polling process; only queued actions install languages.
@main struct DevelopmentCheck {
    static func main() async {
        if CommandLine.arguments.contains(where: { $0.hasPrefix("--queue-") }) {
            do { try await enqueueRequestedActions(); try await DevelopmentJobWorker.run() }
            catch { print("Queue error: \(error.localizedDescription)"); exit(1) }
            return
        }
        if CommandLine.arguments.contains("--run-queue") {
            do { try await DevelopmentJobWorker.run() }
            catch { print("Queue error: \(error.localizedDescription)"); exit(1) }
            return
        }
        guard DevelopmentUpdateStorage.automatic || CommandLine.arguments.contains("--force") else { return }
        if !CommandLine.arguments.contains("--force"), let report = DevelopmentUpdateStorage.load(), report.managers != nil, Date().timeIntervalSince(report.checkedAt) < report.cacheDuration { return }
        do {
            let snapshot = try await DevelopmentEnvironmentService.shared.scan()
            let report = try await DevelopmentUpdateService.shared.check(snapshot: snapshot, force: CommandLine.arguments.contains("--force"))
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: try encoder.encode(report), as: UTF8.self))
        } catch { print("Development update check failed: \(error.localizedDescription)"); exit(1) }
    }

    private static func enqueueRequestedActions() async throws {
        let snapshot = try await DevelopmentEnvironmentService.shared.scan()
        let report = DevelopmentUpdateStorage.load()
        var requests: [DevelopmentJobRequest] = []
        let arguments = Array(CommandLine.arguments.dropFirst())
        var index = 0
        while index < arguments.count {
            let flag = arguments[index]; index += 1
            switch flag {
            case "--queue-retry":
                guard index < arguments.count, let id = UUID(uuidString: arguments[index]),
                      let job = try DevelopmentJobStore.shared.load().first(where: { $0.id == id }),
                      [.failed, .interrupted, .attention].contains(job.status) else { throw DevelopmentError("未找到可重试的失败任务。") }
                requests.append(job.request); index += 1
            case "--queue-manager":
                guard index < arguments.count, let item = report?.managers?.first(where: { $0.name == arguments[index] }), item.available else { throw DevelopmentError("未找到可更新的管理工具。") }
                requests.append(.manager(item)); index += 1
            case "--queue-language":
                guard index + 1 < arguments.count, let tool = DevelopmentTool(rawValue: arguments[index]) else { throw DevelopmentError("语言目标无效。") }
                requests.append(.language(try DevelopmentPlanner.plan(tool: tool, version: arguments[index + 1], snapshot: snapshot))); index += 2
            case "--queue-legacy":
                guard index < arguments.count, DevelopmentLegacyService.candidates(snapshot: snapshot).contains(where: { $0.id == arguments[index] && $0.ready }) else { throw DevelopmentError("未找到可迁移的旧环境。") }
                requests.append(.legacy(arguments[index])); index += 1
            case "--queue-terminal": requests.append(.terminal())
            default: throw DevelopmentError("未知队列参数。")
            }
        }
        let jobs = try DevelopmentJobStore.shared.enqueue(requests)
        print("Queued: " + jobs.map { $0.id.uuidString }.joined(separator: ", "))
    }
}
