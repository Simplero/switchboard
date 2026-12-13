import Foundation

/// Work trees with uncommitted or unpushed work, on this Mac and the other machines. Calvin,
/// 2026-12-13: "let's monitor work trees with uncommitted work … especially if there's no longer an
/// agent, if the agent is closed or archived … I need to know that because I probably need to bring
/// that back up."
///
/// simplero-slot finds them on each machine (`simplero-slot orphans --json`: one row per work tree
/// with real work; it deletes the junk ones by itself). Switchboard asks every 10 minutes, finds the
/// session of each work tree in its own list (that is the truth for open, closed and archived), and
/// the sidebar counts the closed, archived and session-less ones on a button next to Deploy (`orph`).
@MainActor
final class SBOrphans {
    static let shared = SBOrphans()

    struct Row: Equatable {
        /// The machine (nil: this Mac).
        var machine: String?
        var path: String
        var branch: String
        var files: Int
        var unpushed: Int
        /// When a file there last changed (epoch seconds).
        var changed: Double?
        /// The session simplero-slot names as its owner, if any.
        var key: String?
        var name: String?
        /// Where the work tree was before simplero-slot moved it (~/Simplero-14 → ~/Simplero/.slots/14):
        /// sessions started before the move still have the old folder.
        var oldPaths: [String] = []
        /// "slot", "named", "subagent" (a Claude sub-agent's copy, .claude/worktrees/agent-…).
        var place: String = ""
    }

    static let every: Double = 600
    private var rows: [Row] = []
    /// Machines whose look failed (no ssh, no simplero-slot there yet): their old rows stay.
    private var reading = false
    private var timer: Timer?
    private var checkUntil: Double = 0
    private var now: Double { Date().timeIntervalSince1970 }

    /// The command on each machine. The stand-in for checks: SB_ORPHANS_CMD.
    private var command: String {
        ProcessInfo.processInfo.environment["SB_ORPHANS_CMD"]
            ?? #"s="$HOME/Sync/ai/bin/simplero-slot"; [ -x "$s" ] || s="$HOME/.local/bin/simplero-slot"; [ -x "$s" ] && "$s" orphans --json 2>/dev/null"#
    }

    func start() {
        guard timer == nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { Task { @MainActor in await SBOrphans.shared.readAll() } }
        timer = Timer.scheduledTimer(withTimeInterval: Self.every, repeats: true) { _ in
            Task { @MainActor in await SBOrphans.shared.readAll() }
        }
    }

    func readAll() async {
        guard !reading, now >= checkUntil else { return }
        reading = true
        defer { reading = false }
        var targets: [(String?, SBMachines.Machine)] = [(nil, SBMachines.Machine(name: "this-mac", local: true))]
        targets += SBMachines.all.filter { !$0.isLocal }.map { ($0.name, $0) }
        var found: [Row] = []
        for (name, m) in targets {
            let r = await SBMachines.run(m, command, timeout: 90)
            guard r.status == 0, let list = Self.parse(r.out) else {
                found += rows.filter { $0.machine == name }   // keep what it had: one failed look is not "no work"
                continue
            }
            found += list.map { var x = $0; x.machine = name; return x }
        }
        guard now >= checkUntil else { return }
        if found != rows {
            rows = found
            Switchboard.shared.publish()
        }
    }

    /// `simplero-slot orphans --json`: a list of rows (or {"rows": [...]}). Field names are read loosely.
    nonisolated static func parse(_ out: String) -> [Row]? {
        guard let start = out.firstIndex(where: { $0 == "[" || $0 == "{" }),
              let any = try? JSONSerialization.jsonObject(with: Data(out[start...].utf8)) else { return nil }
        let list = (any as? [[String: Any]]) ?? ((any as? [String: Any])?["rows"] as? [[String: Any]]) ?? ((any as? [String: Any])?["orphans"] as? [[String: Any]])
        guard let list else { return nil }
        func num(_ v: Any?) -> Int { (v as? Int) ?? (v as? [Any])?.count ?? Int(v as? String ?? "") ?? 0 }
        func time(_ v: Any?) -> Double? {
            if let d = v as? Double { return d > 1e11 ? d / 1000 : d }
            if let i = v as? Int { return Double(i) > 1e11 ? Double(i) / 1000 : Double(i) }
            if let s = v as? String { return ISO8601DateFormatter().date(from: s)?.timeIntervalSince1970 }
            return nil
        }
        return list.compactMap { d in
            guard let path = (d["path"] ?? d["worktree"] ?? d["dir"]) as? String, !path.isEmpty else { return nil }
            let s = d["session"] as? [String: Any]
            let key = (s?["key"] ?? d["session_key"] ?? d["key"]) as? String
            let name = (s?["name"] ?? d["session_name"]) as? String
            let files = num(d["files_changed"] ?? d["files"] ?? d["changed_files"] ?? d["dirty"] ?? d["uncommitted"])
            let unpushed = num(d["unpushed_commits"] ?? d["unpushed"] ?? d["ahead"])
            guard files > 0 || unpushed > 0 else { return nil }
            return Row(machine: nil, path: path, branch: d["branch"] as? String ?? "", files: files, unpushed: unpushed,
                       changed: time(d["last_change"] ?? d["last_change_at"] ?? d["changed_at"] ?? d["mtime"]),
                       key: (key?.isEmpty ?? true) ? nil : key, name: (name?.isEmpty ?? true) ? nil : name,
                       oldPaths: d["old_paths"] as? [String] ?? [], place: d["place"] as? String ?? "")
        }
    }

    /// The session of a work tree: the one simplero-slot named, else the newest one Switchboard
    /// knows in that folder on that machine (an open one first).
    func session(of r: Row) -> SBEntry? {
        let sb = Switchboard.shared
        if let k = r.key, let e = sb.reg.sessions[k] ?? sb.reg.sessions.values.first(where: { $0.was == k }) { return e }
        let ps = ([r.path] + r.oldPaths).map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        func inside(_ f: String?) -> Bool {
            guard let f else { return false }
            return ps.contains { p in f == p || f.hasPrefix(p + "/") }
        }
        let here = sb.reg.sessions.values.filter { e in
            e.machine == r.machine && e.agent != "shell" && (inside(e.wt_folder) || inside(e.cwd))
        }
        func rank(_ e: SBEntry) -> (Int, Double) { (e.isOpen ? 1 : 0, e.last_activity ?? 0) }
        return here.max { rank($0) < rank($1) }
    }

    /// For the pages: [{"m", "p", "b", "f", "u", "t", "k", "n", "st"}], archived first, then no
    /// session, closed, off and open (newest change first in each part).
    /// st: "archived", "none", "closed", "off" or "open".
    var cards: [[String: Any]] {
        let home = { (p: String) in p.replacingOccurrences(of: #"^/(Users|home)/[^/]+"#, with: "~", options: .regularExpression) }
        // Off (Turn off, or parked): stopped for now on purpose, so not counted (Calvin, 2026-12-13:
        // "closed or archived, but not turned off. Turned off is separate").
        func state(_ e: SBEntry?) -> String {
            guard let e else { return "none" }
            if e.isOpen { return "open" }
            if e.archived == true { return "archived" }
            return e.closed_reason == "off" || e.parked == true ? "off" : "closed"
        }
        let list: [(r: Row, e: SBEntry?, st: String)] = rows.map { r in
            let e = session(of: r)
            return (r, e, state(e))
        }
        // Archived first ("archived means I think I'm done"), then no session, closed, off, open.
        let order = ["archived": 0, "none": 1, "closed": 2, "off": 3, "open": 4]
        let sorted = list.sorted { a, b in
            let ua = order[a.st] ?? 5, ub = order[b.st] ?? 5
            if ua != ub { return ua < ub }
            return (a.r.changed ?? 0) > (b.r.changed ?? 0)
        }
        return sorted.map { x -> [String: Any] in
            let r = x.r
            let t: Any = r.changed.map { Int($0) } ?? NSNull()
            let n: Any = (x.e?.name ?? r.name).map { $0 as Any } ?? NSNull()
            let k: Any = x.e.map { $0.key as Any } ?? NSNull()
            return ["m": r.machine ?? "", "p": home(r.path), "fp": r.path, "b": r.branch, "f": r.files, "u": r.unpushed,
                    "t": t, "k": k, "n": n, "st": x.st, "sa": r.place == "subagent"]
        }
    }

    /// For checks: these rows instead of a look, for 10 minutes.
    func setForCheck(_ list: [[String: Any]]) {
        checkUntil = now + Self.every
        rows = list.compactMap { d in
            guard var r = Self.parse(String(decoding: (try? JSONSerialization.data(withJSONObject: [d])) ?? Data(), as: UTF8.self))?.first else { return nil }
            r.machine = (d["machine"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return r
        }
        Switchboard.shared.publish()
    }

    /// The row's button: its session back (resumed in its work tree, out of the archive), or,
    /// when no session is known, a new Claude session there that looks at the work first.
    func bringBack(k: String?, machine: String?, path: String) async -> (Bool, String) {
        let sb = Switchboard.shared
        if let k, !k.isEmpty, sb.reg.sessions[k] != nil {
            let r = sb.openEntry(k)
            return (r.ok, r.message)
        }
        let first = "This work tree has uncommitted or unpushed work, and no session of it is open. "
            + "Look at what is there (git status, git diff, unpushed commits) and tell me in a few lines what the work is and "
            + "whether it looks worth keeping. Change nothing yet."
        var msg: [String: Any] = ["agent": "claude", "cwd": path, "prompt": first,
                                  "name": "work in " + ((path as NSString).lastPathComponent)]
        if let machine, !machine.isEmpty { msg["machine"] = machine }
        let r = await sb.newSession(msg)
        return (r.ok, r.ok ? "Started a session in that work tree." : r.message)
    }
}
