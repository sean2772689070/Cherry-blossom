import Foundation
import Observation
import MiniCareCore
import AppKit

@MainActor @Observable
public final class TelemetryStore {
    public private(set) var snapshot = MachineSnapshot()
    public private(set) var history: [MetricPoint] = []
    public private(set) var processes: ProcessSnapshot?
    public private(set) var connected = false
    public let profile = MachineProfile.read()
    @ObservationIgnored private let sampler = ProcessSampler()
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var processesRequested = false
    @ObservationIgnored private var samplerHasState = false
    public init() {}
    public func run(includeProcesses: Bool = true, includeHistory: Bool = true) async {
        let token = UUID(); generation = token; processesRequested = includeProcesses
        if !includeHistory, !history.isEmpty { history = [] }
        if !includeProcesses { await resetProcesses() }
        while !Task.isCancelled && generation == token {
            // A pinned but fully covered panel must not keep enumerating every
            // process or rebuilding charts. Reset its baseline only once.
            if !NSApp.windows.contains(where: { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) }) {
                await resetProcesses()
                guard generation == token, !Task.isCancelled else { return }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                continue
            }
            let value = await Task.detached(priority: .utility, operation: { MonitorIPC.fetch() }).value
            guard generation == token, !Task.isCancelled else { return }
            if let value {
                connected = Date().timeIntervalSince(value.updated) < 15 && value.monitorPaused != true
                if value.updated != snapshot.updated || value.monitorPaused != snapshot.monitorPaused || value.sampleInterval != snapshot.sampleInterval { snapshot = value }
                if includeHistory, connected, value.cpuReady, history.last?.date != value.updated {
                    history.append(MetricPoint(cpu: value.cpu, memory: value.memoryFraction * 100, gpu: value.gpu ?? 0, download: value.download, upload: value.upload, date: value.updated, networkReady: value.networkReady == true))
                    if history.count > 60 { history.removeFirst(history.count - 60) }
                }
            } else { connected = false }
            if includeProcesses && connected {
                samplerHasState = true
                let sample = await sampler.sample()
                guard generation == token, !Task.isCancelled else { return }
                processes = sample
            } else {
                await resetProcesses()
                guard generation == token, !Task.isCancelled else { return }
            }
            let interval = snapshot.sampleInterval ?? 2
            do { try await Task.sleep(for: .seconds(interval.isFinite ? min(10, max(1, interval)) : 2)) } catch { return }
        }
    }
    private func resetProcesses() async {
        if processes != nil { processes = nil }
        guard samplerHasState else { return }
        samplerHasState = false
        await sampler.reset()
    }
    public func refreshProcesses() async {
        guard processesRequested else { return }
        let token = generation
        samplerHasState = true
        let sample = await sampler.sample()
        guard generation == token, processesRequested, !Task.isCancelled else { return }
        processes = sample
    }
    public func clearPresentationCache() { history.removeAll(keepingCapacity: true) }
}
