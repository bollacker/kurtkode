import Foundation

/// Reads a pipe to its end on a background thread, so a process writing to it can't stall on a full pipe
/// while another of its pipes is being read. `wait()` returns everything read.
/// Blocking work (waiting for a child process, reading its pipes, writing its stdin) runs on a thread of its own, not
/// GCD's shared pool. That pool has about 64 threads: when that many callers block in it waiting on work queued to the
/// same pool (a pipe read, a stdin write, a termination handler), the queued work never runs and nothing returns. The
/// full test suite, running many git commands at once, hung that way for hours.
public enum OwnThread {
    public static func run(_ name: String = "kurtkode.blocking", _ body: @escaping @Sendable () -> Void) {
        let t = Thread(block: body)
        t.name = name
        t.qualityOfService = .userInitiated
        t.start()
    }
}

final class PipeDrain: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let done = DispatchSemaphore(value: 0)

    init(_ handle: FileHandle) {
        OwnThread.run("kurtkode.pipe-drain") { [self] in
            let d = handle.readDataToEndOfFile()
            lock.withLock { data = d }
            done.signal()
        }
    }

    func wait() -> Data {
        done.wait()
        return lock.withLock { data }
    }

    /// Everything read, waiting at most `timeout` seconds for the end (nil: no limit); nil when it hasn't ended by then
    /// (another process still holds the pipe open).
    func wait(timeout: Double?) -> Data? {
        guard let timeout else { return wait() }
        guard done.wait(timeout: .now() + timeout) == .success else { return nil }
        return lock.withLock { data }
    }
}

/// A flag set on one thread and read on another.
final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}
