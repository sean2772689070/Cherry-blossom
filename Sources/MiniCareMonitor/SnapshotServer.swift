import Foundation
import Darwin
import MiniCareCore

/// Snapshot bytes are protected by the lock; all socket I/O runs on one serial queue.
final class SnapshotServer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data("{}".utf8)
    private var lastClient = -Double.infinity
    var hasRecentClient: Bool { lock.withLock { ProcessInfo.processInfo.systemUptime - lastClient < 15 } }
    private let descriptor: Int32
    private let listener: DispatchSourceRead

    init?() {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        unlink(MonitorIPC.socketPath)
        var address = MonitorIPC.address()
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0, listen(descriptor, 8) == 0 else { close(descriptor); return nil }
        chmod(MonitorIPC.socketPath, 0o600)
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        self.descriptor = descriptor
        listener = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: DispatchQueue(label: "local.sean.MiniCare.ipc", qos: .utility))
        listener.setEventHandler { [weak self] in self?.serve() }
        listener.setCancelHandler { close(descriptor) }
        listener.resume()
    }
    func update(_ data: Data) { lock.withLock { self.data = data } }
    func stop() { listener.cancel(); unlink(MonitorIPC.socketPath) }
    private func serve() {
        while true {
            let client = accept(descriptor, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { continue }
            lock.withLock { lastClient = ProcessInfo.processInfo.systemUptime }
            var timeout = timeval(tv_sec: 0, tv_usec: 200000)
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var noSignal: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            let snapshot = lock.withLock { data }
            snapshot.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let sent = send(client, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
                    if sent <= 0 { break }; offset += sent
                }
            }
        }
    }
}
