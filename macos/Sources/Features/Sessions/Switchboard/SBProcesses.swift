import Darwin
import Foundation

/// Process facts the session tracker needs, read straight from the kernel
/// (no `ps` or `lsof`): which processes run on a terminal, their arguments and
/// environment, their folder, and the git branch of that folder.
enum SBProcesses {
    /// Every process id on this Mac.
    static func allPIDs() -> [pid_t] {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(n) + 128)
        let got = pids.withUnsafeMutableBytes { buf in
            proc_listallpids(buf.baseAddress, Int32(buf.count))
        }
        guard got > 0 else { return [] }
        return Array(pids.prefix(Int(got))).filter { $0 > 0 }
    }

    /// The device number of the controlling terminal of a process, if it has one.
    static func ttyDevice(_ pid: pid_t) -> UInt32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        let dev = info.e_tdev
        return dev == UInt32.max || dev == 0 ? nil : dev
    }

    /// The device number of a terminal path such as /dev/ttys012.
    static func deviceOf(ttyPath: String) -> UInt32? {
        guard !ttyPath.isEmpty else { return nil }
        let path = ttyPath.hasPrefix("/dev/") ? ttyPath : "/dev/" + ttyPath
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return UInt32(bitPattern: st.st_rdev)
    }

    /// Arguments and environment of a process (empty for processes we may not read).
    static func argsAndEnv(_ pid: pid_t) -> (args: [String], env: [String: String])? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
        var i = 4
        // The executable path, then padding NULs.
        while i < size && buf[i] != 0 { i += 1 }
        while i < size && buf[i] == 0 { i += 1 }
        func next() -> String? {
            guard i < size else { return nil }
            let start = i
            while i < size && buf[i] != 0 { i += 1 }
            let s = String(decoding: buf[start..<i], as: UTF8.self)
            i += 1
            return s
        }
        var args: [String] = []
        for _ in 0..<max(0, argc) {
            guard let a = next() else { break }
            args.append(a)
        }
        // A program that renames itself (Pi: process.title) blanks its arguments in place: the
        // NULs that are left go before the environment, which is still there.
        while i < size && buf[i] == 0 { i += 1 }
        var env: [String: String] = [:]
        while let e = next(), !e.isEmpty {
            if let eq = e.firstIndex(of: "=") {
                env[String(e[..<eq])] = String(e[e.index(after: eq)...])
            }
        }
        return (args, env)
    }

    /// The working folder of a process.
    /// The conversation an Antigravity CLI (agy) process runs: it keeps
    /// ~/.gemini/antigravity-cli/presence/<conversation id>.lock open.
    static func agyConversation(_ pid: pid_t) -> String? {
        func lock(_ p: pid_t) -> String? {
            for path in openFiles(p) where path.contains("/antigravity-cli/presence/") && path.hasSuffix(".lock") {
                let id = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
                if !id.isEmpty { return id }
            }
            return nil
        }
        // Its own files first; then its child processes (a wrapper script that starts the real agy).
        if let id = lock(pid) { return id }
        return withChildren(pid).dropFirst().lazy.compactMap(lock).first
    }

    /// The paths of the files a process has open.
    static func openFiles(_ pid: pid_t) -> [String] {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
        let got = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard got > 0 else { return [] }
        let want = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        var out: [String] = []
        for fd in fds.prefix(Int(got) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var vi = vnode_fdinfowithpath()
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &vi, want) == want else { continue }
            let path = withUnsafeBytes(of: vi.pvip.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            if !path.isEmpty { out.append(path) }
        }
        return out
    }

    /// When a process started (seconds since 1970).
    static func startTime(_ pid: pid_t) -> Double? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
    }

    /// The parent of a process.
    static func parent(_ pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }

    /// The interactive shell of a terminal (by its device): the shell that login (or the terminal
    /// itself) started. When it has the prompt, the terminal's foreground group is this shell.
    static func loginShell(onTTY dev: UInt32) -> pid_t? {
        let on = allPIDs().filter { ttyDevice($0) == dev }
        let here = Set(on)
        return on.filter { p in
            guard isShell(Int(p)) else { return false }
            guard let pp = parent(p) else { return true }
            return !here.contains(pp) || name(Int(pp)) == "login"
        }.min()
    }

    /// A process and all the processes it started (a wrapper script or node runs the real agent).
    static func withChildren(_ pid: pid_t) -> [pid_t] {
        var kids: [pid_t: [pid_t]] = [:]
        for p in allPIDs() { if let pp = parent(p) { kids[pp, default: []].append(p) } }
        var out = [pid]
        var i = 0
        while i < out.count, out.count < 200 {
            out += kids[out[i]] ?? []
            i += 1
        }
        return out
    }

    /// The Codex conversations (threads) a Codex process has open: it keeps
    /// ~/.codex/thread-writer-locks/<thread id>.lock open for each. Its child processes too.
    static func codexThreads(_ pid: pid_t) -> [String] {
        var ids: [String] = []
        for p in withChildren(pid) {
            for path in openFiles(p) where path.contains("/thread-writer-locks/") && path.hasSuffix(".lock") {
                let id = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
                if !id.isEmpty, !ids.contains(id) { ids.append(id) }
            }
        }
        return ids
    }

    static func cwd(_ pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw -> String in
            let bytes = raw.bindMemory(to: UInt8.self)
            let end = bytes.firstIndex(of: 0) ?? bytes.count
            return String(decoding: bytes[..<end], as: UTF8.self)
        }
        return path.isEmpty ? nil : path
    }

    /// The program with this process id is a shell (zsh, bash, fish…).
    /// The program name of a process (cheap: no arguments or environment read).
    static func name(_ pid: Int) -> String? {
        guard pid > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: 256)
        guard proc_name(Int32(pid), &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(cString: buf)
    }

    static func isShell(_ pid: Int) -> Bool {
        guard pid > 0 else { return false }
        var buf = [CChar](repeating: 0, count: 256)
        guard proc_name(Int32(pid), &buf, UInt32(buf.count)) > 0 else { return false }
        var name = String(cString: buf)
        if name.hasPrefix("-") { name.removeFirst() }
        return ["zsh", "bash", "fish", "sh", "dash", "ksh", "tcsh", "nu"].contains(name)
    }

    static func isAlive(_ pid: Int) -> Bool {
        pid > 0 && (kill(pid_t(pid), 0) == 0 || errno == EPERM)
    }

    /// The branch checked out in a folder (what `git rev-parse --abbrev-ref HEAD` says:
    /// "HEAD" when detached), read from the files; nil outside a git repository.
    /// Work in a git checkout that is not on GitHub yet: uncommitted changes, or commits that
    /// were not pushed (to the branch's upstream, else to origin/master).
    static func hasUnsavedWork(_ dir: String) -> Bool {
        func git(_ args: [String]) -> String? {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", dir] + args
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return nil }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) : nil
        }
        if let s = git(["status", "--porcelain"]), !s.isEmpty { return true }
        let ahead = git(["rev-list", "--count", "@{u}..HEAD"]) ?? git(["rev-list", "--count", "origin/master..HEAD"]) ?? "0"
        return (Int(ahead) ?? 0) > 0
    }

    static func gitBranch(_ cwd: String?) -> String? {
        guard var dir = cwd, !dir.isEmpty else { return nil }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { return nil }
        while true {
            let dotGit = (dir as NSString).appendingPathComponent(".git")
            if fm.fileExists(atPath: dotGit, isDirectory: &isDir) {
                var gitDir = dotGit
                if !isDir.boolValue {
                    // A worktree or submodule: ".git" is a file that says where the git dir is.
                    guard let text = try? String(contentsOfFile: dotGit, encoding: .utf8),
                          let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
                    let p = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                    gitDir = p.hasPrefix("/") ? p : (dir as NSString).appendingPathComponent(p)
                }
                guard let head = try? String(contentsOfFile: (gitDir as NSString).appendingPathComponent("HEAD"), encoding: .utf8) else { return nil }
                let h = head.trimmingCharacters(in: .whitespacesAndNewlines)
                if h.hasPrefix("ref: refs/heads/") { return String(h.dropFirst("ref: refs/heads/".count)) }
                if h.hasPrefix("ref: ") { return String(h.dropFirst("ref: ".count)) }
                return "HEAD"
            }
            let parent = (dir as NSString).deletingLastPathComponent
            if parent == dir || parent.isEmpty { return nil }
            dir = parent
        }
    }

    static let agents: Set<String> = ["claude", "codex", "opencode", "grok", "agy", "antigravity", "pi"]

    /// Which coding agent a command line is (claude, codex, opencode, grok, agy, pi), or nil.
    /// agy is Google's Antigravity CLI; its program is called antigravity. Pi (pi.dev) runs on
    /// node and names itself "pi" once it runs, which blanks the rest of its command line.
    /// One-shot runs (claude -p, codex exec, opencode run, …) are not sessions.
    static func agentKind(_ args: [String]) -> String? {
        guard !args.isEmpty else { return nil }
        var first = (args[0] as NSString).lastPathComponent
        var restStart = 1
        if ["node", "bun", "python3", "python"].contains(first), args.count > 1 {
            first = (args[1] as NSString).lastPathComponent
            restStart = 2
        }
        guard agents.contains(first) else { return nil }
        let rest = args.dropFirst(restStart).prefix(3)
        if first == "claude" && (args.contains("-p") || args.contains(where: { $0.hasPrefix("--print") })) { return nil }
        if first == "codex" && rest.contains(where: { ["exec", "app-server", "mcp", "proto"].contains($0) }) { return nil }
        if first == "opencode" && rest.contains(where: { ["run", "serve", "mcp"].contains($0) }) { return nil }
        if first == "pi" {
            if args.contains(where: { ["-p", "--print", "--mode", "--list-models", "--export"].contains($0) || $0.hasPrefix("--mode=") }) { return nil }
            let sub: Set<String> = ["install", "remove", "uninstall", "update", "list", "config", "auth", "mcp"]
            if let a = args.dropFirst(restStart).first, sub.contains(a) { return nil }
        }
        if first == "antigravity" { first = "agy" }
        if first == "agy" {
            if args.contains(where: { ["-p", "--print", "--prompt"].contains($0) || $0.hasPrefix("--print=") || $0.hasPrefix("--prompt=") }) { return nil }
            let sub: Set<String> = ["acp", "agent", "agents", "changelog", "help", "install", "mcp", "mic-serve", "models",
                                    "plugin", "plugins", "remote-control", "update"]
            if let a = args.dropFirst(restStart).first, sub.contains(a) { return nil }
        }
        return first
    }
}
