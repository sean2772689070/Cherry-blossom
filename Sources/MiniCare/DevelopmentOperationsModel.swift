import Foundation
import Combine
import MiniCareDevelopment

@MainActor final class DevelopmentOperationsModel: ObservableObject {
    static let shared = DevelopmentOperationsModel()
    @Published private(set) var jobs: [DevelopmentJob] = []
    @Published var message: String?
    private var polling: Task<Void, Never>?
    private var lastModification: Date?
    private var attemptedResume = false
    var activeCount: Int { jobs.filter { $0.status.active }.count }
    var completionToken: String { jobs.filter { !$0.status.active }.map { $0.id.uuidString + $0.status.rawValue }.joined() }
    var workerURL: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Library/DevelopmentUpdateCheck") }

    func start() {
        guard polling == nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                try? await Task.sleep(for: .seconds(self.activeCount > 0 ? 1 : 5))
            }
        }
    }

    func refresh(force: Bool = false) async {
        do {
            let previous = lastModification
            let values = try await Task.detached(priority: .utility) { () -> (Date?, [DevelopmentJob]?) in
                let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MiniCare/DevelopmentJobs/queue.json")
                let date = (try? FileManager.default.attributesOfItem(atPath: directory.path))?[.modificationDate] as? Date
                if !force, date == previous { return (date, nil) }
                return (date, try DevelopmentJobStore.shared.load())
            }.value
            lastModification = values.0
            if let jobs = values.1 { self.jobs = jobs }
            if !attemptedResume {
                attemptedResume = true
                if jobs.contains(where: { $0.status.active }) { try DevelopmentJobStore.launchWorker(executable: workerURL) }
            }
        } catch { message = error.localizedDescription }
    }

    func enqueue(_ requests: [DevelopmentJobRequest]) async {
        do {
            let executable = workerURL
            let count = try await Task.detached(priority: .utility) {
                let jobs = try DevelopmentJobStore.shared.enqueue(requests)
                try DevelopmentJobStore.launchWorker(executable: executable)
                return jobs.count
            }.value
            message = count > 0 ? "已加入 \(count) 项后台任务，可以继续使用其他功能。" : "相同环境的任务已在队列中，无需重复提交。"
            await refresh(force: true)
        } catch { message = "任务未能启动：" + error.localizedDescription }
    }

    func cancel(_ job: DevelopmentJob) async {
        do { try await Task.detached { try DevelopmentJobStore.shared.cancel(job.id) }.value; await refresh(force: true) }
        catch { message = error.localizedDescription }
    }
    func retry(_ job: DevelopmentJob) async { await enqueue([job.request]) }
    func resume() {
        do { try DevelopmentJobStore.launchWorker(executable: workerURL); message = "已唤起后台队列。中断的任务会保留记录，复检后可单独重试。" }
        catch { message = error.localizedDescription }
    }
    func clearFinished() async {
        do { try await Task.detached { try DevelopmentJobStore.shared.clearFinished() }.value; await refresh(force: true) }
        catch { message = error.localizedDescription }
    }
}
