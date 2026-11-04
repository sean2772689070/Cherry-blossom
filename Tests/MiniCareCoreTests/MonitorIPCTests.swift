import Foundation
import Darwin
import Testing
@testable import MiniCareCore

private func socketFixture(_ action: @escaping @Sendable (Int32) -> Void) throws -> (String, Task<Void, Never>) {
    let path = "/tmp/minicare-test-\(UUID().uuidString).sock"
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    #expect(descriptor >= 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        raw.initializeMemory(as: UInt8.self, repeating: 0)
        raw.copyBytes(from: path.utf8)
    }
    let bound = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard bound == 0, listen(descriptor, 1) == 0 else { close(descriptor); unlink(path); throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    let task = Task.detached {
        defer { close(descriptor); unlink(path) }
        let client = accept(descriptor, nil, nil)
        guard client >= 0 else { return }
        defer { close(client) }
        var noSignal: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        action(client)
    }
    return (path, task)
}

@Test func monitorIPCAcceptsCompleteSnapshotAndRejectsOversizedResponse() async throws {
    var value = MachineSnapshot(); value.cpu = 42; value.cpuReady = true
    let encoded = try JSONEncoder().encode(value)
    let (path, worker) = try socketFixture { descriptor in encoded.withUnsafeBytes { _ = send(descriptor, $0.baseAddress, $0.count, 0) } }
    #expect(MonitorIPC.fetch(path: path)?.cpu == 42)
    await worker.value
    let (oversize, oversizedWorker) = try socketFixture { descriptor in encoded.withUnsafeBytes { _ = send(descriptor, $0.baseAddress, $0.count, 0) } }
    #expect(MonitorIPC.fetch(path: oversize, maximumBytes: encoded.count - 1) == nil)
    await oversizedWorker.value
}

@Test func monitorIPCDeadlineBoundsDribblingPeer() async throws {
    let (path, worker) = try socketFixture { descriptor in
        for _ in 0..<20 {
            var byte: UInt8 = 32
            if send(descriptor, &byte, 1, 0) <= 0 { break }
            Thread.sleep(forTimeInterval: 0.025)
        }
    }
    let started = ProcessInfo.processInfo.systemUptime
    #expect(MonitorIPC.fetch(path: path, timeout: 0.12) == nil)
    #expect(ProcessInfo.processInfo.systemUptime - started < 0.4)
    await worker.value
}
