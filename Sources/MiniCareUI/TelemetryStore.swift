import Foundation
import Observation
import MiniCareCore

@MainActor @Observable
public final class TelemetryStore {
    public private(set) var snapshot = MachineSnapshot()
    public private(set) var history: [MetricPoint] = []
    public private(set) var processes: ProcessSnapshot?
    public private(set) var connected = false
    public let profile = MachineProfile.read()
    @ObservationIgnored private let sampler = ProcessSampler()
    @ObservationIgnored private var generation = UUID()
    public init() {}
    public func run(includeProcesses: Bool = true) async {
        let token = UUID(); generation = token
        if !includeProcesses { processes = nil; await sampler.reset() }
        while !Task.isCancelled {
            if let value = await Task.detached(priority: .utility, operation: { MonitorIPC.fetch() }).value {
                guard generation == token, !Task.isCancelled else { return }
                connected = Date().timeIntervalSince(value.updated) < 15 && value.monitorPaused != true
                snapshot = value
                if value.cpuReady, history.last?.date != value.updated {
                    history.append(MetricPoint(cpu: value.cpu, memory: value.memoryFraction * 100, gpu: value.gpu ?? 0, download: value.download, upload: value.upload, date: value.updated))
                    if history.count > 60 { history.removeFirst(history.count - 60) }
                }
            } else { connected = false }
            if includeProcesses && snapshot.monitorPaused != true {
                let sample = await sampler.sample()
                guard generation == token, !Task.isCancelled else { return }
                processes = sample
            } else if snapshot.monitorPaused == true { processes = nil; await sampler.reset() }
            do { try await Task.sleep(for: .seconds(snapshot.sampleInterval ?? 2)) } catch { return }
        }
    }
    public func refreshProcesses() async { processes = await sampler.sample() }
    public func clearPresentationCache() { history.removeAll(keepingCapacity: true) }
}
