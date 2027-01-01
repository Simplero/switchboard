import Foundation

/// Small pieces that keep background work from crashing the app (the crash audit of 2026-12-31).

/// Ends a program after `seconds` unless it ended first. The timer sends SIGTERM to the pid read
/// when the timer starts and never touches the Process object, which belongs to the thread that
/// waits for it (isRunning and terminate() from a timer thread raced waitUntilExit there).
final class SBKillTimer: @unchecked Sendable {
    private let lock = NSLock()
    private var ended = false
    private let pid: pid_t

    init(_ p: Process, after seconds: Double) {
        pid = p.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [self] in
            lock.lock(); defer { lock.unlock() }
            if !ended, pid > 0 { kill(pid, SIGTERM) }
        }
    }

    /// The program ended (call it after waitUntilExit).
    func done() {
        lock.lock(); ended = true; lock.unlock()
    }
}

enum SBFetch {
    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var status = 0
        var data: Data?
        var failed = false
    }

    /// A request that waits at most `wait` seconds for its answer: the HTTP status (0: none) and
    /// the body. The answer goes over under a lock, and a request past its wait is canceled: before,
    /// an answer that came after the wait wrote the caller's variables while it read them.
    static func sync(_ req: URLRequest, wait: Double) -> (status: Int, data: Data?, failed: Bool) {
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        let task = URLSession.shared.dataTask(with: req) { d, resp, err in
            box.lock.lock()
            box.status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            box.data = d
            box.failed = err != nil
            box.lock.unlock()
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + wait) == .timedOut {
            task.cancel()
            return (0, nil, true)
        }
        box.lock.lock(); defer { box.lock.unlock() }
        return (box.status, box.data, box.failed)
    }
}

extension FileHandle {
    /// Append to a file without raising: the old writeData: raises an Objective-C exception on a
    /// full disk or a closed pipe (EPIPE), and nothing catches that; the app ends.
    func appendSafely(_ data: Data) {
        _ = try? seekToEnd()
        try? write(contentsOf: data)
    }
}

enum SBISODate {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var memo: [String: Date] = [:]
    nonisolated(unsafe) private static let formatter = ISO8601DateFormatter()

    /// A time from the usage APIs ("2026-12-02T18:00:00.123+00:00"), fractions dropped. The same
    /// few strings come at every publish: a new formatter and a regular expression each time cost
    /// 1.1 ms for one choice of login (loginWithRoom); from the memo it is under 1 µs.
    static func date(_ s: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        if let d = memo[s] { return d }
        guard let d = formatter.date(from: s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)) else { return nil }
        if memo.count > 2_000 { memo.removeAll() }
        memo[s] = d
        return d
    }
}
