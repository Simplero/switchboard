import Foundation

/// The git work tree a session works in, for the panel above its terminal: its branch, how
/// many files and lines it changed (as GitHub counts a pull request: against where the branch
/// left the default branch, with uncommitted and new files), and its dev server.
enum SBWorktree {
    struct Info: Equatable {
        var top: String
        var branch: String
        var files: Int
        var add: Int
        var del: Int
        /// The main checkout on the default branch: its changes are every session's, so no count.
        var shared: Bool
        var server: Server?
        /// Commits on this branch that the default branch does not have, and the other way round
        /// (as of the last fetch).
        var ahead = 0
        var behind = 0
        /// Files with uncommitted changes (and new files), relative to `top`.
        var dirty: [String] = []
        /// The default branch (master, main).
        var def = "master"
    }

    struct Server: Equatable {
        let label: String
        let url: String
        let up: Bool
    }

    /// Prints top=, branch=, shared=, files=, add=, del= for the folder in $1 (nothing outside
    /// git). Runs here and, through the helper, on other machines. Takes no git locks.
    static let script = #"""
cd "$1" 2>/dev/null || exit 0
export GIT_OPTIONAL_LOCKS=0
top=$(git rev-parse --show-toplevel 2>/dev/null) || exit 0
br=$(git rev-parse --abbrev-ref HEAD 2>/dev/null)
def=$(git symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null)
[ -n "$def" ] || def=origin/master
git rev-parse -q --verify "$def" >/dev/null 2>&1 || def=HEAD
base=$(git merge-base HEAD "$def" 2>/dev/null) || base=HEAD
shared=0
if [ "$(git rev-parse --git-dir 2>/dev/null)" = "$(git rev-parse --git-common-dir 2>/dev/null)" ] && [ "$br" = "${def#origin/}" ]; then shared=1; fi
echo "top=$top"; echo "branch=$br"; echo "shared=$shared"; echo "def=${def#origin/}"
if [ "$def" != HEAD ]; then
  lr=$(git rev-list --left-right --count "$def"...HEAD 2>/dev/null)
  echo "behind=$(echo "$lr" | awk '{print $1+0}')"; echo "ahead=$(echo "$lr" | awk '{print $2+0}')"
fi
git -C "$top" status --porcelain --untracked-files=all 2>/dev/null | head -2000 | while IFS= read -r l; do
  p=${l:3}; case $p in *' -> '*) p=${p##* -> };; esac
  echo "d=$p"
done
[ "$shared" = 1 ] && exit 0
cd "$top" || exit 0
git diff --numstat "$base" 2>/dev/null | awk '{f++; if ($1 != "-") a += $1; if ($2 != "-") d += $2} END {print "tracked=" f+0; print "add=" a+0; print "del=" d+0}'
git ls-files --others --exclude-standard 2>/dev/null | head -300 | {
  n=0; l=0
  while IFS= read -r f; do
    n=$((n+1))
    if [ -f "$f" ] && [ "$(wc -c < "$f")" -lt 1000000 ] && grep -Iq . "$f"; then l=$((l + $(wc -l < "$f"))); fi
  done
  echo "new=$n"; echo "newlines=$l"
}
"""#

    /// Read the output of `script`.
    static func parse(_ out: String) -> Info? {
        var kv: [String: String] = [:]
        var dirty: [String] = []
        for line in out.split(separator: "\n") {
            if line.hasPrefix("d=") {
                var p = String(line.dropFirst(2))
                if p.hasPrefix("\""), p.hasSuffix("\""), p.count >= 2 { p = String(p.dropFirst().dropLast()) }
                if !p.isEmpty { dirty.append(p) }
                continue
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            kv[String(line[..<eq])] = String(line[line.index(after: eq)...])
        }
        guard let top = kv["top"], !top.isEmpty else { return nil }
        let n = { (k: String) in Int(kv[k]?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0 }
        return Info(top: top, branch: kv["branch"] ?? "", files: n("tracked") + n("new"),
                    add: n("add") + n("newlines"), del: n("del"), shared: kv["shared"] == "1", server: nil,
                    ahead: n("ahead"), behind: n("behind"), dirty: dirty, def: (kv["def"].flatMap { $0.isEmpty || $0 == "HEAD" ? nil : $0 }) ?? "master")
    }

    /// The work tree of a folder on this Mac, with its dev server (slow: run it off the main thread).
    static func local(_ folder: String, commands: String) -> Info? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", script, "sb-worktree", folder]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:" + (env["PATH"] ?? "")
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        guard var info = parse(String(decoding: data, as: UTF8.self)) else { return nil }
        info.server = server(for: info.top, commands: commands)
        return info
    }

    // MARK: Dev server (puma-dev)

    /// The Simplero account the dev pages open in.
    static var devAccount: String { UserDefaults.standard.string(forKey: "sessions.devAccount") ?? "calvintest3" }

    /// The dev server of a work tree: the puma-dev link (~/.puma-dev/<name>) that points at it.
    /// A slot (~/Simplero-3, link "3") opens https://<account>.simplero.3.test, the main
    /// checkout (link "simplero") https://<account>.simplero.test. `up`: its Puma runs (puma-dev
    /// starts it at the first request, so the link works either way).
    static func server(for top: String, commands: String) -> Server? {
        let dir = SBPaths.home + "/.puma-dev"
        let fm = FileManager.default
        let real = realPath(top)
        let names = ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { name in
            guard let dest = try? fm.destinationOfSymbolicLink(atPath: dir + "/" + name) else { return false }
            return realPath(dest.hasPrefix("/") ? dest : dir + "/" + dest) == real
        }
        guard !names.isEmpty else { return nil }
        let up: (String) -> Bool = { n in commands.contains("/.puma-dev/" + n + "/tmp/puma-dev-") }
        var name = names[0]
        if let n = names.first(where: { Int($0) != nil }) { name = n }
        if names.contains("simplero") { name = "simplero" }
        if let n = names.first(where: up) { name = n }
        let url: String, label: String
        if let n = Int(name) {
            url = "https://\(devAccount).simplero.\(n).test/admin?autologin_user=true"
            label = "Slot \(n)"
        } else if name == "simplero" {
            url = "https://\(devAccount).simplero.test/admin?autologin_user=true"
            label = "Main server"
        } else {
            url = "https://\(name).test"
            label = name + ".test"
        }
        return Server(label: label, url: url, up: up(name))
    }

    static func realPath(_ p: String) -> String {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        return realpath(SBPaths.expand(p), &buf) != nil ? String(cString: buf) : SBPaths.expand(p)
    }

    /// Every process's command line (to see which Pumas run), once per look.
    static func commands() -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "command="]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Slots

    /// The slot (~/Simplero-N) each Claude process claimed with simplero-slot, by its process id:
    /// a session that started in ~/Simplero works there.
    static func slotsByOwner() -> [Int: String] {
        let dir = SBPaths.home + "/.cache/simplero-slot"
        var out: [Int: String] = [:]
        for f in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where f.hasSuffix(".json") {
            let n = String(f.dropLast(5))
            guard Int(n) != nil, let j = SBFiles.readJSON(dir + "/" + f) as? [String: Any],
                  let pid = (j["pid"] as? NSNumber)?.intValue else { continue }
            let path = SBPaths.home + "/Simplero-" + n
            if FileManager.default.fileExists(atPath: path) { out[pid] = path }
        }
        return out
    }
}

// MARK: Changes (the diff browser)

extension SBWorktree {
    /// The changes themselves, for Changes. $1 the folder; $2 "branch" (against where the branch
    /// left the default branch, with uncommitted and new files) or "files" (a shared checkout:
    /// only the files that follow, against the last commit). Prints sections, each after a line
    /// with \x1E and its name. Takes no git locks.
    static let diffScript = #"""
d=$1; case $d in "~"*) d="$HOME${d#\~}";; esac
cd "$d" 2>/dev/null || { echo "NOFOLDER"; exit 0; }
export GIT_OPTIONAL_LOCKS=0
top=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "NOGIT"; exit 0; }
cd "$top" || exit 0
mode=$2; shift 2
br=$(git rev-parse --abbrev-ref HEAD 2>/dev/null)
def=$(git symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null)
[ -n "$def" ] || def=origin/master
git rev-parse -q --verify "$def" >/dev/null 2>&1 || def=HEAD
base=$(git merge-base HEAD "$def" 2>/dev/null) || base=HEAD
[ "$mode" = files ] && base=HEAD
sec(){ printf '\036%s\n' "$1"; }
sec info
echo "top=$top"; echo "branch=$br"; echo "def=${def#origin/}"; echo "base=$(git rev-parse --short "$base" 2>/dev/null)"
echo "remote=$(git config --get remote.origin.url 2>/dev/null)"
if git rev-parse -q --verify "refs/remotes/origin/$br" >/dev/null 2>&1; then echo "pushed=1"; else echo "pushed=0"; fi
if [ "$def" != HEAD ]; then
  lr=$(git rev-list --left-right --count "$def"...HEAD 2>/dev/null)
  echo "behind=$(echo "$lr" | awk '{print $1+0}')"; echo "ahead=$(echo "$lr" | awk '{print $2+0}')"
fi
sec commits
[ "$mode" = files ] || git log --no-color --format='%h%x09%ct%x09%an%x09%s' "$base"..HEAD 2>/dev/null | head -300
sec status
git status --porcelain --untracked-files=all -- "$@" 2>/dev/null | head -3000
untracked(){
  git ls-files --others --exclude-standard -- "$@" 2>/dev/null | head -300 | while IFS= read -r f; do
    if [ -f "$f" ] && [ "$(wc -c < "$f")" -lt 1000000 ]; then git diff --no-color --no-ext-diff --src-prefix=a/ --dst-prefix=b/ --no-index -- /dev/null "$f" 2>/dev/null; fi
  done
}
sec branch
{ git diff --no-color --no-ext-diff --src-prefix=a/ --dst-prefix=b/ -w -M "$base" -- "$@" 2>/dev/null; untracked "$@"; } | head -c 8000000
[ "$mode" = files ] && exit 0
sec uncommitted
{ git diff --no-color --no-ext-diff --src-prefix=a/ --dst-prefix=b/ -w -M HEAD -- "$@" 2>/dev/null; untracked "$@"; } | head -c 8000000
"""#

    /// Run `diffScript` on this Mac (slow: off the main thread).
    static func localDiff(_ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", diffScript, "sb-diff"] + args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:" + (env["PATH"] ?? "")
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        return String(decoding: data, as: UTF8.self)
    }

    /// The output of `diffScript` as the page takes it.
    static func parseDiff(_ out: String) -> [String: Any] {
        if out.hasPrefix("NOFOLDER") { return ["error": "The folder is not there any more."] }
        if out.hasPrefix("NOGIT") { return ["error": "This folder is not in a git repository."] }
        var sections: [String: String] = [:]
        for part in out.components(separatedBy: "\u{1E}").dropFirst() {
            guard let nl = part.firstIndex(of: "\n") else { sections[part] = ""; continue }
            sections[String(part[..<nl])] = String(part[part.index(after: nl)...])
        }
        guard let infoText = sections["info"] else { return ["error": "Switchboard could not read the changes."] }
        var info: [String: Any] = [:]
        for line in infoText.split(separator: "\n") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let k = String(line[..<eq]), v = String(line[line.index(after: eq)...])
            info[k] = ["ahead", "behind"].contains(k) ? (Int(v) ?? 0) as Any : v as Any
        }
        let commits: [[String]] = (sections["commits"] ?? "").split(separator: "\n").map { $0.components(separatedBy: "\t") }.filter { $0.count >= 4 }
        let status: [[String]] = (sections["status"] ?? "").split(separator: "\n").compactMap { l in
            guard l.count > 3 else { return nil }
            var p = String(l.dropFirst(3))
            if let r = p.range(of: " -> ") { p = String(p[r.upperBound...]) }
            if p.hasPrefix("\""), p.hasSuffix("\""), p.count >= 2 { p = String(p.dropFirst().dropLast()) }
            return [String(l.prefix(2)), p]
        }
        let branch = sections["branch"] ?? "", unc = sections["uncommitted"]
        var r: [String: Any] = ["info": info, "commits": commits, "status": status, "branch": branch,
                                "truncated": branch.utf8.count >= 8_000_000 || (unc?.utf8.count ?? 0) >= 8_000_000]
        if let unc { r["uncommitted"] = unc }
        return r
    }
}

/// The files a Claude conversation changed with its Edit and Write tools, read from its
/// transcript a piece at a time (only what is new since the last look), so a session in a shared
/// checkout counts only its own files. Changes made by other means (a script, sed) are not seen.
enum SBEdits {
    private static let lock = NSLock()
    private static var cache: [String: (path: String, offset: UInt64, files: Set<String>)] = [:]
    private static let re = try! NSRegularExpression(
        pattern: #""name":"(?:Edit|Write|MultiEdit|NotebookEdit)","input":\{"(?:file_path|notebook_path)":"((?:[^"\\]|\\.)*)""#)

    /// Absolute paths; nil without a transcript on this Mac. Slow the first time for a long
    /// conversation: call it off the main thread.
    static func files(_ sid: String) -> Set<String>? {
        lock.lock()
        var hit = cache[sid]
        lock.unlock()
        if hit == nil {
            guard let p = SBBackground.transcriptPath(sid) else { return nil }
            hit = (p, 0, [])
        }
        guard var h = hit, let fh = FileHandle(forReadingAtPath: h.path) else { return hit?.files }
        defer { try? fh.close() }
        let size = ((try? FileManager.default.attributesOfItem(atPath: h.path))?[.size] as? NSNumber)?.uint64Value ?? 0
        if size < h.offset { h.offset = 0; h.files = [] }
        let piece = 8 << 20
        while h.offset < size {
            try? fh.seek(toOffset: h.offset)
            let chunk = fh.readData(ofLength: piece)
            if chunk.isEmpty { break }
            var part = chunk
            if let nl = chunk.lastIndex(of: 0x0A) {
                part = chunk[chunk.startIndex...nl]
            } else if chunk.count < piece {
                break   // a line that is still being written: it comes with the next look
            }
            h.offset += UInt64(part.count)
            let text = String(decoding: part, as: UTF8.self)
            for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let r = Range(m.range(at: 1), in: text) else { continue }
                let raw = String(text[r])
                let path = raw.contains("\\") ? ((try? JSONSerialization.jsonObject(with: Data("\"\(raw)\"".utf8), options: .fragmentsAllowed)) as? String ?? raw) : raw
                h.files.insert(path)
            }
        }
        lock.lock()
        cache[sid] = h
        lock.unlock()
        return h.files
    }
}
