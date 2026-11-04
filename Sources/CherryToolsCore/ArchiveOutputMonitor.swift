import Foundation

/// Directory scans run independently of the codec's 200 ms safety loop.
/// A slow volume cannot postpone memory, cancellation, or timeout checks.
final class ArchiveOutputMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var scanning = false
    private var cancelled = false
    private var nextScan = 0.0
    private var failure: Error?
    private var checkingSpace = false
    private var nextSpaceCheck = 0.0
    private let root: URL
    private let progress: ArchiveProgress?
    private let check: @Sendable (URL, @escaping @Sendable () -> Bool, ArchiveProgress?) throws -> Void
    init(_ root: URL, check: @escaping @Sendable (URL, @escaping @Sendable () -> Bool, ArchiveProgress?) throws -> Void = {
        try SevenZipCodec.checkOutput($0, stopped: $1, progress: $2)
    }) { self.root = root; self.check = check; progress = ArchiveActivity.progress }
    func cancel() { lock.withLock { cancelled = true } }
    func poll(now: Double) throws {
        let checkSpace = lock.withLock { () -> Bool in
            guard !cancelled, !checkingSpace, now >= nextSpaceCheck else { return false }
            checkingSpace = true; nextSpaceCheck = now + 2
            return true
        }
        if checkSpace {
            DispatchQueue.global(qos: .utility).async { [self] in
                do { try ArchiveTools.checkFreeSpace(root) }
                catch { lock.withLock { if !cancelled { failure = error } } }
                lock.withLock { checkingSpace = false }
            }
        }
        let start = try lock.withLock { () throws -> Bool in
            if let failure { throw failure }
            guard !cancelled, !scanning, now >= nextScan else { return false }
            scanning = true
            return true
        }
        guard start else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            let began = ProcessInfo.processInfo.systemUptime
            do {
                try check(root, { self.lock.withLock { self.cancelled } }, progress)
            } catch {
                lock.withLock { if !cancelled { failure = error } }
            }
            lock.withLock {
                scanning = false
                // Keep repeated metadata walks below ~10% duty cycle.
                nextScan = ProcessInfo.processInfo.systemUptime + max(5, (ProcessInfo.processInfo.systemUptime - began) * 9)
            }
        }
    }
}
