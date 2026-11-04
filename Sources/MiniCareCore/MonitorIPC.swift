import Foundation
import Darwin

public enum MonitorIPC {
    public static var socketPath: String { "/tmp/minicare-\(getuid())/monitor.sock" }
    public static func address() -> sockaddr_un { address(path: socketPath) }
    private static func address(path: String) -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            raw.copyBytes(from: path.utf8.prefix(raw.count - 1))
        }
        return address
    }
    public static func fetch() -> MachineSnapshot? { fetch(path: socketPath) }

    /// A single deadline covers connection and all reads, including a peer that
    /// repeatedly sends only a few bytes. No blocking operation owns a UI worker.
    static func fetch(path: String, timeout: TimeInterval = 1, maximumBytes: Int = 131072) -> MachineSnapshot? {
        guard timeout.isFinite, timeout > 0, maximumBytes > 0, path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var address = address(path: path)
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if status != 0 {
            guard errno == EINPROGRESS || errno == EAGAIN,
                  wait(descriptor, events: Int16(POLLOUT), deadline: deadline) else { return nil }
            var error: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else { return nil }
        }
        var uid: uid_t = 0; var gid: gid_t = 0
        guard getpeereid(descriptor, &uid, &gid) == 0, uid == getuid() else { return nil }
        var data = Data()
        data.reserveCapacity(min(maximumBytes, 8192))
        var buffer = [UInt8](repeating: 0, count: min(maximumBytes, 8192))
        while wait(descriptor, events: Int16(POLLIN), deadline: deadline) {
            let count = recv(descriptor, &buffer, buffer.count, 0)
            if count == 0 { return try? JSONDecoder().decode(MachineSnapshot.self, from: data) }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                return nil
            }
            guard count <= maximumBytes - data.count else { return nil }
            data.append(contentsOf: buffer.prefix(count))
        }
        return nil
    }

    private static func wait(_ descriptor: Int32, events: Int16, deadline: TimeInterval) -> Bool {
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return false }
            var request = pollfd(fd: descriptor, events: events, revents: 0)
            let milliseconds = Int32(min(Double(Int32.max), max(1, ceil(remaining * 1000))))
            let result = poll(&request, 1, milliseconds)
            if result > 0 { return request.revents & (events | Int16(POLLHUP)) != 0 && request.revents & Int16(POLLNVAL) == 0 }
            if result == 0 || errno != EINTR { return false }
        }
    }
}
