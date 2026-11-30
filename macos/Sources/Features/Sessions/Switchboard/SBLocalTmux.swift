import Darwin
import Foundation

/// Sessions on this Mac that run in tmux: "Keep running when Switchboard quits (tmux)" in the
/// new-session form. They run through the same helper as the sessions on another machine
/// (SBMachines: ~/.local/bin/switchboard-remote, the tmux server `tmux -L switchboard`, a tmux
/// session `sb-<id>` each), installed on this Mac. A terminal of Switchboard attaches to the
/// tmux session with no ssh. The agent runs in tmux, not in the terminal: when Switchboard
/// quits or crashes, it keeps running, and at the next start Switchboard attaches a terminal
/// to it again (Switchboard.reattachTmux). Close, Archive and Park end it, as for any session.
///
/// The scan finds the agent on the tmux pane's terminal (`tmux list-clients` says which
/// terminal of Switchboard shows which tmux session), so its process, login, folder,
/// conversation and screen read as for a session that runs in the terminal itself.
enum SBLocalTmux {
    private static let env = ProcessInfo.processInfo.environment

    /// The tmux server's name (a test copy uses its own: SWITCHBOARD_TMUX).
    static let socketName: String = env["SWITCHBOARD_TMUX"].flatMap { $0.isEmpty ? nil : $0 } ?? "switchboard"

    /// This Mac, for the helper (SBMachines.run runs it here, with no ssh). A test copy's
    /// stand-ins: SWITCHBOARD_CLAUDE, SWITCHBOARD_AGENT_BIN, SWITCHBOARD_AGENT_HOME.
    static let machine = SBMachines.Machine(
        name: "this Mac",
        claude: env["SWITCHBOARD_CLAUDE"].flatMap { $0.isEmpty ? nil : $0 },
        tmux: socketName == "switchboard" ? nil : socketName,
        agents: env["SWITCHBOARD_AGENT_BIN"].flatMap { $0.isEmpty ? nil : $0 },
        agent_home: env["SWITCHBOARD_AGENT_HOME"].flatMap { $0.isEmpty ? nil : $0 },
        local: true)

    /// Where Homebrew puts tmux (an app started from the Dock has no Homebrew on its PATH).
    static var tmuxPath: String? {
        ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// tmux is on this Mac: the new-session form offers the choice.
    static var available: Bool { tmuxPath != nil }

    /// The environment for the helper when Switchboard runs it: Homebrew's and ~/.local/bin on the PATH.
    static var environment: [String: String] {
        var e = ProcessInfo.processInfo.environment
        var seen = Set<String>()
        let path = ["/opt/homebrew/bin", "/usr/local/bin", SBPaths.home + "/.local/bin"]
            + (e["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        e["PATH"] = path.filter { seen.insert($0).inserted }.joined(separator: ":")
        if e["LANG"] == nil { e["LANG"] = "en_US.UTF-8" }
        e.removeValue(forKey: "TMUX")
        return e
    }

    /// Set when Switchboard quits: a terminal that goes away then must not end its agent.
    nonisolated(unsafe) static var quitting = false

    // MARK: What runs in tmux now

    struct Snapshot {
        /// The ids of the tmux sessions that run (sb-<id>).
        var sessions = Set<String>()
        /// The terminal of each session's pane (/dev/ttys…), by id.
        var panes: [String: String] = [:]
        /// The tmux session each attached terminal shows, by that terminal (/dev/ttys…).
        var clients: [String: String] = [:]
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: (at: Double, snap: Snapshot) = (0, Snapshot())

    /// The tmux server's socket: there only while it runs (or after it crashed).
    private static var socketPath: String {
        let dir = env["TMUX_TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp"
        return dir + "/tmux-\(getuid())/" + socketName
    }

    /// What runs in tmux now, at most `maxAge` seconds old. One tmux command; none at all
    /// while there is no tmux server. Safe from any thread.
    static func snapshot(maxAge: Double = 1) -> Snapshot {
        let t = Date().timeIntervalSince1970
        lock.lock()
        let c = cached
        lock.unlock()
        if t - c.at < maxAge { return c.snap }
        var snap = Snapshot()
        if let tmux = tmuxPath, FileManager.default.fileExists(atPath: socketPath) {
            let out = run(tmux, ["-L", socketName, "list-panes", "-a", "-F", "p #{session_name} #{pane_tty}", ";",
                                 "list-clients", "-F", "c #{client_tty} #{session_name}"])
            for line in out.split(separator: "\n") {
                let w = line.split(separator: " ").map(String.init)
                guard w.count == 3 else { continue }
                if w[0] == "p", w[1].hasPrefix("sb-") {
                    let id = String(w[1].dropFirst(3))
                    snap.sessions.insert(id)
                    if snap.panes[id] == nil { snap.panes[id] = w[2] }
                } else if w[0] == "c", w[2].hasPrefix("sb-") {
                    snap.clients[w[1]] = String(w[2].dropFirst(3))
                }
            }
        }
        lock.lock()
        cached = (t, snap)
        lock.unlock()
        return snap
    }

    /// The tty devices of every tmux pane: the agents on them are Switchboard's, never "elsewhere".
    static func paneDevices() -> Set<UInt32> {
        Set(snapshot().panes.values.compactMap { SBProcesses.deviceOf(ttyPath: $0) })
    }

    /// The tmux session of a session here that runs now: the agent's own id, or the id it started
    /// with (Codex, Grok and Antigravity start on an id Switchboard makes). Nil: it does not run.
    static func running(_ e: SBEntry, fresh: Bool = false) -> String? {
        guard e.machine == nil, let start = e.tmux else { return nil }
        let s = snapshot(maxAge: fresh ? 0 : 1).sessions
        if let sid = e.session_id, s.contains(sid) { return sid }
        return s.contains(start) ? start : nil
    }

    /// Run a program, its output (empty after 3 s with no answer).
    private static func run(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.environment = environment
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : ""
    }
}
