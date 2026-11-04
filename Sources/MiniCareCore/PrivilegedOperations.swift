import Foundation
import Darwin
import CNativeSensors
import ServiceManagement
import Security

public struct PrivilegedResult: Sendable {
    public let ok: Bool
    public let message: String
    public let raw: String
    public init(ok: Bool, message: String, raw: String) { self.ok = ok; self.message = message; self.raw = raw }
}

public enum PrivilegedOperations {
    public static let socketPath = "/tmp/minicare-privileged.sock"

    /// Read-only integration probe executed by the signed application itself.
    /// Two incomplete frames must expire without blocking independent STATUS calls.
    public static func transportDiagnostics() -> [String: String] {
        func slowConnection() -> Int32 {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return -1 }
            var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { bytes in bytes.initializeMemory(as: UInt8.self, repeating: 0); bytes.copyBytes(from: Array(socketPath.utf8).prefix(bytes.count - 1)) }
            let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
            guard result == 0 else { close(fd); return -1 }
            var tv = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var noSignal: Int32 = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            let frame = "\(getuid())\nF"
            _ = frame.withCString { send(fd, $0, strlen($0), 0) }
            return fd
        }
        let slow = [slowConnection(), slowConnection()]
        defer { for fd in slow where fd >= 0 { close(fd) } }
        guard slow.allSatisfy({ $0 >= 0 }) else { return ["passed": "false", "error": "connection failed"] }
        var worst = 0.0
        for _ in 0..<8 {
            let start = ProcessInfo.processInfo.systemUptime
            let result = request("STATUS")
            guard result.ok else { return ["passed": "false", "error": result.message] }
            worst = max(worst, (ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        Thread.sleep(forTimeInterval: 1.2)
        var expired = true
        for fd in slow { var byte: UInt8 = 0; if recv(fd, &byte, 1, 0) != 0 { expired = false } }
        return ["passed": String(expired && worst < 500), "absolute_deadlines": String(expired), "worst_status_ms": String(format: "%.3f", worst), "status_calls": "8", "hardware_writes": "0"]
    }

    public static func request(_ command: String, timeout: TimeInterval = 3) -> PrivilegedResult {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return PrivilegedResult(ok: false, message: "无法创建权限连接。", raw: "") }
        defer { close(fd) }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX); address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            raw.copyBytes(from: Array(socketPath.utf8).prefix(raw.count - 1))
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { return PrivilegedResult(ok: false, message: "权限助手尚未安装或未运行。", raw: "") }
        var peerUID: uid_t = 0, peerGID: gid_t = 0
        guard getpeereid(fd, &peerUID, &peerGID) == 0, peerUID == 0 else { return PrivilegedResult(ok: false, message: "权限助手身份检查失败。", raw: "") }
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        let line = getuid().description + "\n" + command + "\n"
        _ = line.withCString { Darwin.send(fd, $0, strlen($0), 0) }
        var data = Data(); var buffer = [UInt8](repeating: 0, count: 1024)
        while data.count < 16384 {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { break }
            data.append(contentsOf: buffer.prefix(n))
            if buffer.prefix(n).contains(10) { break }
        }
        let raw = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = raw.hasPrefix("OK")
        return PrivilegedResult(ok: ok, message: ok ? String(raw.dropFirst(2)).trimmingCharacters(in: .whitespaces) : (raw.isEmpty ? "权限助手没有返回结果。" : raw), raw: raw)
    }
}

public struct MemoryCleanupResult: Sendable {
    public let before: UInt64
    public let after: UInt64
    public let reclaimed: Int64
    public let message: String
    public let privileged: Bool
}

public actor MemoryReclaimer {
    private static let coordinator = MemoryReclaimer()
    private var lastRequest = -Double.infinity
    private var running = false
    public static func reclaim() async -> MemoryCleanupResult { await coordinator.perform() }
    private func perform() async -> MemoryCleanupResult {
        guard HelperInstaller.installationSupported else {
            return MemoryCleanupResult(before: 0, after: 0, reclaimed: 0, message: HelperInstaller.unavailableReason, privileged: false)
        }
        let sensors = Sensors()
        let memory = await sensors.memoryOnly(), before = memory.used
        guard memory.valid else { return MemoryCleanupResult(before: before, after: before, reclaimed: 0, message: "内存统计不可用，未请求缓存回收。", privileged: false) }
        guard !running, ProcessInfo.processInfo.systemUptime - lastRequest >= 60 else { return MemoryCleanupResult(before: before, after: before, reclaimed: 0, message: "请至少间隔 60 秒再整理，避免反复回收缓存。", privileged: false) }
        guard let pressure = memory.pressure, pressure >= 2 else { return MemoryCleanupResult(before: before, after: before, reclaimed: 0, message: memory.pressure == nil ? "内存压力未知，未请求系统缓存回收。" : "当前内存压力正常，系统会自动管理缓存，无需整理。", privileged: false) }
        running = true; lastRequest = ProcessInfo.processInfo.systemUptime
        defer { running = false }
        _ = mc_relieve_own_memory()
        let response = await Task.detached(priority: .utility) { PrivilegedOperations.request("PURGE") }.value
        try? await Task.sleep(for: .milliseconds(500))
        let after = await sensors.memoryOnly().used
        return MemoryCleanupResult(before: before, after: after, reclaimed: Int64(before) - Int64(after), message: response.message, privileged: response.ok)
    }
}

@MainActor public enum HelperInstaller {
    public nonisolated static let unavailableReason = "当前构建不具备权限助手所需的签名，提供只读硬件监测；风扇写入与提权缓存回收不可用。"
    public nonisolated static let installationSupported: Bool = {
        if Bundle.main.object(forInfoDictionaryKey: "CherrySupportsPrivilegedHelper") as? Bool == false { return false }
        var code: SecCode?, requirement: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString("certificate root = H\"200085BDDD2FA4AA9BA9C8E56065535DB981BC61\"" as CFString, [], &requirement) == errSecSuccess, let requirement else { return false }
        return SecCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess
    }()
    public static let service = SMAppService.daemon(plistName: "com.sean.MiniCare.privileged.plist")
    public static func install() throws {
        guard installationSupported else { throw NSError(domain: "MiniCare.HelperInstall", code: 2, userInfo: [NSLocalizedDescriptionKey: unavailableReason]) }
        // The private local certificate cannot register this daemon through
        // SMAppService. Isolate the legacy signed installer at the C boundary.
        var description = [CChar](repeating: 0, count: 2048)
        guard mc_install_local_helper(&description, Int32(description.count)) else {
            let message = String(decoding: description.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            throw NSError(domain: "MiniCare.HelperInstall", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }
    public static var status: String {
        guard installationSupported else { return unavailableReason }
        return switch service.status {
        case .enabled: "权限助手已登记"
        case .requiresApproval: "请在系统登录项与扩展中批准权限助手"
        case .notRegistered: "权限助手未安装"
        case .notFound: "本地权限助手需通过连接状态检查"
        @unknown default: "未知权限状态"
        }
    }
}
