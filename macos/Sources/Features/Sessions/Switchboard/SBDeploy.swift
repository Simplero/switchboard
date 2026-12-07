import Foundation

/// The Deploy button at the top of the sidebar (`dep` in the payload). A click starts a GitHub
/// Actions workflow (workflow_dispatch) with your own `gh` login; then the button follows the run.
///
/// The buttons come from deploy-buttons.json in the data folder, a list of
/// {"label", "repo", "workflow", "ref", "inputs", "tag", "to", "running", "done", "failed"}.
/// A second button (Deploy Staging, Metrics) is one more entry there, no code change. When the
/// file is missing, Switchboard writes the one default entry: Deploy (Simplero/Simplero, deploy.yml).
/// A test copy writes none and never starts a workflow (`deployBlocked`).
///
/// "36 new" counts the commits between the `tag` and the `ref` (GitHub's compare API, no local
/// checkout). The button cannot start a run while any run of that workflow is queued or in
/// progress, also one someone else started on GitHub: the workflow's concurrency group would only
/// queue a second deploy behind the first, not refuse it.
///
/// Looked at every 60 s; every 5 s while a run is queued or in progress, and for 90 s after a
/// click until the new run shows up. Off the main thread. No `gh` or no buttons: no button.
/// SWITCHBOARD_GH: another `gh` (for checks with a stand-in). SWITCHBOARD_DEPLOY_EVERY: seconds
/// between looks when nothing runs (for checks; 60 by default).
@MainActor
final class SBDeploy {
    static let shared = SBDeploy()

    nonisolated static let path = SBPaths.data + "/deploy-buttons.json"

    nonisolated static let gh: String? = {
        if let p = ProcessInfo.processInfo.environment["SWITCHBOARD_GH"], !p.isEmpty {
            return FileManager.default.isExecutableFile(atPath: p) ? p : nil
        }
        return SBPRs.gh
    }()

    /// The installed Switchboard's own bundle id (install-sessions-app.sh). Any other id is a copy:
    /// a QA copy (com.simplero.ghostty-sessions.qa, GSQA, GSQI, GSQM…) or a build run from build/.
    nonisolated static let realBundleID = "com.simplero.ghostty-sessions"

    /// Why this app may not start a GitHub workflow, or nil when it may. Only the real Switchboard
    /// (its own bundle id, the default data folder) deploys. A copy deploys only with
    /// SWITCHBOARD_QA_ALLOW_DEPLOY=1, for checks with a stand-in gh (SWITCHBOARD_GH): a QA copy's
    /// phone check once pressed the default button and deployed Simplero to production.
    nonisolated static let deployBlocked: String? = {
        let env = ProcessInfo.processInfo.environment
        if env["SWITCHBOARD_QA_ALLOW_DEPLOY"] == "1" { return nil }
        let id = Bundle.main.bundleIdentifier ?? ""
        guard id != realBundleID || SBPaths.overridden else { return nil }
        return "This is a test copy of Switchboard (\(id.isEmpty ? "no bundle id" : id)\(SBPaths.overridden ? ", its own data folder" : "")): "
            + "it never starts a GitHub workflow. Deploy from the real Switchboard, or set SWITCHBOARD_QA_ALLOW_DEPLOY=1 with a stand-in gh."
    }()

    nonisolated static let idleEvery: Double = Double(ProcessInfo.processInfo.environment["SWITCHBOARD_DEPLOY_EVERY"] ?? "") ?? 60

    struct Button: Sendable {
        let id: String
        let label: String
        let repo: String
        let workflow: String
        let ref: String
        let inputs: [(String, String)]
        /// The git tag of what runs now ("deployed"): the count is the commits from it to `ref`.
        let tag: String?
        /// Where it goes, for the question before it starts ("production").
        let to: String?
        /// The words on the button while it runs, when it finished, when it failed.
        let running: String
        let done: String
        let failed: String
    }

    struct Run: Sendable {
        let id: Int
        /// "queued", "in_progress", "waiting", "pending", "requested" or "completed".
        let status: String
        /// When completed: "success", "failure", "cancelled", "timed_out", …
        let conclusion: String?
        let url: String
        let started: Double
        let updated: Double
        let by: String

        var active: Bool { status != "completed" }

        func json(_ extra: [String: Any] = [:]) -> [String: Any] {
            var o: [String: Any] = ["s": status, "c": conclusion ?? "", "u": url, "t": Int(started), "e": Int(updated), "by": by]
            for (k, v) in extra { o[k] = v }
            return o
        }
    }

    /// One commit that goes out: its PR number (0: none in the message), the message's first
    /// line without the PR number and the ENG- prefix, and who wrote it. `login` is the GitHub
    /// user of the commit's author; for a squash merge that is the PR's author (also when SDev
    /// merges it). `name` is the git author name ("Owais"), for the list.
    struct Commit: Sendable {
        let n: Int
        let title: String
        let login: String
        let name: String
        /// When it landed on the branch (the committer date: for a squash merge, the merge), epoch
        /// seconds; 0 when not known.
        var at: Double = 0
    }

    /// What one look at GitHub found.
    struct Look: Sendable {
        var runs: [Run]? = nil
        var count: Int? = nil
        var commits: [Commit]? = nil
        var error: String? = nil
    }

    private struct State {
        /// The newest runs (newest first), from the last look that worked.
        var runs: [Run] = []
        var count: Int?
        var commits: [Commit] = []
        var error: String?
        var lookedAt: Double = 0
        var comparedAt: Double = 0
        /// A click started a run at this time; it shows as Starting until GitHub lists it.
        var startedAt: Double?
        var looking = false
    }

    private(set) var buttons: [Button] = []
    private var state: [String: State] = [:]
    private var timer: Timer?
    /// Your GitHub login: a run someone else started says who.
    private var me: String?

    private var now: Double { Date().timeIntervalSince1970 }

    func start() {
        guard timer == nil else { return }
        buttons = Self.loadButtons()
        guard Self.gh != nil, !buttons.isEmpty else { return }
        if let gh = Self.gh {
            Task.detached(priority: .utility) {
                let r = Self.run(gh, ["api", "user", "--jq", ".login"], timeout: 15)
                let login = r.map { $0.out.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                await MainActor.run { if r?.code == 0, !login.isEmpty { SBDeploy.shared.me = login; Switchboard.shared.publish() } }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { Task { @MainActor in SBDeploy.shared.tick() } }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            Task { @MainActor in SBDeploy.shared.tick() }
        }
    }

    /// The buttons for the sidebar. Empty: no button.
    var cards: [[String: Any]] {
        guard Self.gh != nil else { return [] }
        return buttons.map { b in
            let s = state[b.id] ?? State()
            // The run that blocks a new one: in progress first, else the oldest queued one.
            let active = s.runs.first { $0.status == "in_progress" } ?? s.runs.last { $0.active }
            let last = s.runs.first { !$0.active }
            let ok = s.runs.first { !$0.active && $0.conclusion == "success" }
            var o: [String: Any] = [
                "id": b.id, "l": b.label, "to": b.to ?? "", "rw": b.running, "dw": b.done, "fw": b.failed,
                "n": s.count.map { $0 as Any } ?? NSNull(),
                // [number, title, who, mine, when]: mine (1) is a commit by your own GitHub login;
                // when: epoch seconds it landed on the branch (0: not known).
                "c": s.commits.map { [$0.n, $0.title, Self.who($0), self.isMine($0) ? 1 : 0, Int($0.at)] as [Any] },
                "repo": b.repo,
                "me": me != nil,
                "act": active.map { $0.json(["me": me != nil && $0.by == me]) } ?? NSNull(),
                "last": last.map { $0.json() } ?? NSNull(),
                "okAt": ok.map { Int($0.updated) as Any } ?? NSNull(),
                "start": s.startedAt.map { Int($0) as Any } ?? NSNull(),
                "err": s.error ?? NSNull(),
                "known": s.lookedAt > 0,
            ]
            if b.tag == nil { o["n"] = NSNull() }
            return o
        }
    }

    private func isMine(_ c: Commit) -> Bool {
        guard let me, !me.isEmpty else { return false }
        return c.login.caseInsensitiveCompare(me) == .orderedSame
    }

    /// The name the list shows for a commit's author: the git name, else the login. A bot shows
    /// as its app ("simplero-sdev-bot[bot]" → "SDev").
    nonisolated static func who(_ c: Commit) -> String {
        let bot = c.login.hasSuffix("[bot]") || c.name.hasSuffix("[bot]")
        if bot {
            let l = (c.login.isEmpty ? c.name : c.login).replacingOccurrences(of: "[bot]", with: "")
            if l.lowercased().contains("sdev") { return "SDev" }
            return l.replacingOccurrences(of: "-bot", with: "")
        }
        let n = c.name.trimmingCharacters(in: .whitespaces)
        return n.isEmpty ? c.login : n
    }

    private var cardsJSON: Data? { try? JSONSerialization.data(withJSONObject: cards, options: [.sortedKeys]) }

    // MARK: Looking

    private func tick() {
        for b in buttons { lookIfDue(b) }
    }

    private func fast(_ s: State) -> Bool {
        s.runs.contains { $0.active } || (s.startedAt.map { now - $0 < 90 } ?? false)
    }

    private func lookIfDue(_ b: Button, force: Bool = false) {
        var s = state[b.id] ?? State()
        guard !s.looking else { return }
        // A click that GitHub never listed: after 90 s it stops saying Starting.
        if let t = s.startedAt, now - t >= 90 { s.startedAt = nil; state[b.id] = s; Switchboard.shared.publish() }
        let due = force || now - s.lookedAt >= (fast(s) ? 5 : Self.idleEvery)
        guard due, let gh = Self.gh else { return }
        // The count changes with each merge: once a minute, and right when a run ends.
        let compare = b.tag != nil && (force || now - s.comparedAt >= Self.idleEvery)
        s.looking = true
        state[b.id] = s
        Task.detached(priority: .utility) {
            let look = Self.look(b, gh: gh, compare: compare)
            await MainActor.run { SBDeploy.shared.apply(b, look, compared: compare) }
        }
    }

    private func apply(_ b: Button, _ look: Look, compared: Bool) {
        let before = cardsJSON
        var s = state[b.id] ?? State()
        s.looking = false
        let wasActive = s.runs.contains { $0.active }
        if let runs = look.runs {
            s.runs = runs
            s.lookedAt = now
            // The run the click started is listed: follow it.
            if let t = s.startedAt, runs.contains(where: { $0.started >= t - 30 }) { s.startedAt = nil }
        } else {
            s.lookedAt = now   // try again at the next interval, not at once
        }
        if compared {
            s.comparedAt = now
            if look.count != nil || look.error == nil {
                s.count = look.count
                s.commits = look.commits ?? []
            }
        }
        s.error = look.error
        state[b.id] = s
        // publish() builds the whole payload: only when the button changed.
        if cardsJSON != before { Switchboard.shared.publish() }
        // A run just ended: the tag moved, count again now.
        if wasActive && !s.runs.contains(where: { $0.active }) && b.tag != nil { s.comparedAt = 0; state[b.id] = s; lookIfDue(b, force: true) }
    }

    nonisolated private static func look(_ b: Button, gh: String, compare: Bool) -> Look {
        var l = Look()
        let runsPath = "repos/\(b.repo)/actions/workflows/\(b.workflow)/runs?per_page=10"
        if let r = run(gh, ["api", runsPath], timeout: 20) {
            if r.code == 0, let runs = parseRuns(r.out) { l.runs = runs } else { l.error = message(r, "GitHub did not list the runs of \(b.workflow).") }
        } else { l.error = "gh did not answer." }
        if compare, let tag = b.tag {
            // Only the count and each commit's first line and author: the full answer lists every
            // file. GitHub lists at most the newest 250 commits; the question says how many older
            // ones it left out. The commit's author is the PR's author (squash merges), so no
            // lookup per PR.
            let jq = "{ahead_by, cs: [.commits[] | {m: (.commit.message | split(\"\\n\")[0]), l: (.author.login // \"\"), a: (.commit.author.name // \"\"), d: (.commit.committer.date // \"\")}]}"
            if let r = run(gh, ["api", "repos/\(b.repo)/compare/\(tag)...\(b.ref)", "--jq", jq], timeout: 20) {
                if r.code == 0, let (n, cs) = parseCompare(r.out) { l.count = n; l.commits = cs.reversed() }
                else if l.error == nil { l.error = message(r, "GitHub did not compare \(tag) with \(b.ref).") }
            }
        }
        return l
    }

    nonisolated static func parseRuns(_ out: String) -> [Run]? {
        guard let j = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any],
              let list = j["workflow_runs"] as? [[String: Any]] else { return nil }
        let iso = ISO8601DateFormatter()
        func t(_ v: Any?) -> Double? { (v as? String).flatMap { iso.date(from: $0) }?.timeIntervalSince1970 }
        return list.compactMap { o in
            guard let id = (o["id"] as? NSNumber)?.intValue else { return nil }
            let actor = (o["triggering_actor"] as? [String: Any])?["login"] as? String ?? (o["actor"] as? [String: Any])?["login"] as? String ?? ""
            let started = t(o["run_started_at"]) ?? t(o["created_at"]) ?? 0
            return Run(id: id, status: o["status"] as? String ?? "completed",
                       conclusion: (o["conclusion"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                       url: o["html_url"] as? String ?? "", started: started,
                       updated: t(o["updated_at"]) ?? started, by: actor)
        }
    }

    /// The count and the commits, oldest first: from the jq answer (`cs`), an older one (`msgs`,
    /// first lines only) or GitHub's full answer (`commits`).
    nonisolated static func parseCompare(_ out: String) -> (Int, [Commit])? {
        guard let j = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any],
              let n = (j["ahead_by"] as? NSNumber)?.intValue else { return nil }
        let iso = ISO8601DateFormatter()
        func commit(_ msg: String, _ login: String, _ name: String, _ date: String? = nil) -> Commit {
            let (num, title) = commitLine(msg)
            let at = date.flatMap { iso.date(from: $0) }?.timeIntervalSince1970 ?? 0
            return Commit(n: num, title: title, login: login, name: name, at: at)
        }
        if let cs = j["cs"] as? [[String: Any]] {
            return (n, cs.map { commit($0["m"] as? String ?? "", $0["l"] as? String ?? "", $0["a"] as? String ?? "", $0["d"] as? String) })
        }
        if let msgs = j["msgs"] as? [String] { return (n, msgs.map { commit($0, "", "") }) }
        let commits = (j["commits"] as? [[String: Any]]) ?? []
        return (n, commits.compactMap { o in
            let c = o["commit"] as? [String: Any]
            guard let msg = (c?["message"] as? String)?.split(separator: "\n").first.map(String.init) else { return nil }
            return commit(msg, (o["author"] as? [String: Any])?["login"] as? String ?? "", (c?["author"] as? [String: Any])?["name"] as? String ?? "",
                          (c?["committer"] as? [String: Any])?["date"] as? String)
        })
    }

    /// "ENG-47825: Release skill: first Play submission (#44222)" → (44222, "Release skill: first Play submission").
    nonisolated static func commitLine(_ msg: String) -> (Int, String) {
        var s = msg.trimmingCharacters(in: .whitespaces)
        var n = 0
        if let r = s.range(of: #"\s*\(#(\d+)\)\s*$"#, options: .regularExpression) {
            n = Int(s[r].filter(\.isNumber)) ?? 0
            s.removeSubrange(r)
        }
        if let r = s.range(of: #"^[A-Z][A-Z0-9]*-\d+:\s*"#, options: .regularExpression) { s.removeSubrange(r) }
        return (n, s)
    }

    // MARK: Starting

    /// The sidebar's Deploy (after its question): start the workflow, unless a run is queued or in
    /// progress (looked at again first).
    func deploy(_ id: String) async -> (Bool, String) {
        if let why = Self.deployBlocked { return (false, why) }
        guard let gh = Self.gh else { return (false, "Switchboard cannot find gh (GitHub's command-line tool). Install it with: brew install gh") }
        guard let b = buttons.first(where: { $0.id == id }) ?? (id.isEmpty ? buttons.first : nil) else { return (false, "There is no button “\(id)” in \(Self.path).") }
        var s = state[b.id] ?? State()
        if let t = s.startedAt, now - t < 90 { return (false, "\(b.label) already started \(Int(now - t)) s ago. Switchboard follows the run.") }
        s.startedAt = now   // Starting… shows at once; nobody can click twice
        state[b.id] = s
        Switchboard.shared.publish()
        let result: (ok: Bool, message: String) = await Task.detached(priority: .userInitiated) {
            let look = Self.look(b, gh: gh, compare: false)
            guard let runs = look.runs else {
                return (false, look.error ?? "GitHub did not list the runs of \(b.workflow), so Switchboard did not start a new one.")
            }
            if let r = runs.first(where: { $0.active }) {
                let who = r.by.isEmpty ? "" : " (started by \(r.by))"
                return (false, "A run of \(b.workflow) is already \(r.status == "in_progress" ? "in progress" : "queued")\(who). Switchboard did not start another one. The button follows that run.")
            }
            // Checked again right before the one call that starts a run.
            if let why = Self.deployBlocked { return (false, why) }
            var args = ["workflow", "run", b.workflow, "-R", b.repo, "--ref", b.ref]
            for (k, v) in b.inputs { args += ["-f", "\(k)=\(v)"] }
            guard let r = Self.run(gh, args, timeout: 30) else { return (false, "gh did not answer in 30 s. Look on GitHub whether the run started.") }
            if r.code != 0 { return (false, Self.message(r, "GitHub did not start \(b.workflow).")) }
            return (true, "\(b.label) started.")
        }.value
        var s2 = state[b.id] ?? State()
        if !result.ok { s2.startedAt = nil }
        state[b.id] = s2
        Switchboard.shared.publish()
        lookIfDue(b, force: true)
        return result
    }

    // MARK: The list of buttons

    nonisolated static let defaultButtons: [[String: Any]] = [[
        "label": "Deploy", "repo": "Simplero/Simplero", "workflow": "deploy.yml", "ref": "master",
        "inputs": ["action": "deploy"], "tag": "deployed", "to": "production",
        "running": "Deploying", "done": "Deployed", "failed": "Deploy failed",
    ]]

    nonisolated static func loadButtons() -> [Button] {
        var list = SBFiles.readJSON(path) as? [[String: Any]]
        // A test copy gets no default button: it would deploy Simplero to production.
        if list == nil, !FileManager.default.fileExists(atPath: path), deployBlocked == nil {
            list = defaultButtons
            if let d = try? JSONSerialization.data(withJSONObject: defaultButtons, options: [.prettyPrinted, .sortedKeys]) {
                _ = SBFiles.writeAtomic(d, path)
            }
        }
        var seen = Set<String>()
        return (list ?? []).compactMap { o in
            guard let label = (o["label"] as? String)?.trimmingCharacters(in: .whitespaces), !label.isEmpty,
                  let repo = o["repo"] as? String, repo.contains("/"),
                  let workflow = o["workflow"] as? String, !workflow.isEmpty else { return nil }
            var id = (o["id"] as? String) ?? label.lowercased().replacingOccurrences(of: " ", with: "-")
            while !seen.insert(id).inserted { id += "-2" }
            let inputs = ((o["inputs"] as? [String: Any]) ?? [:]).map { ($0.key, "\($0.value)") }.sorted { $0.0 < $1.0 }
            let tag = (o["tag"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return Button(id: id, label: label, repo: repo, workflow: workflow, ref: o["ref"] as? String ?? "master",
                          inputs: inputs, tag: tag, to: (o["to"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                          running: o["running"] as? String ?? "\(label): running",
                          done: o["done"] as? String ?? "\(label): done",
                          failed: o["failed"] as? String ?? "\(label) failed")
        }
    }

    // MARK: Running gh

    /// Run gh; its output and its error text (gh writes why it failed there). Nil when it did not start or answer in time.
    nonisolated static func run(_ exe: String, _ args: [String], timeout: Double) -> (code: Int32, out: String, err: String)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = SBBackground.toolEnv()
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let box = RunBox()
        let errDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async { box.err = err.fileHandleForReading.readDataToEndOfFile(); errDone.signal() }
        let timer = DispatchWorkItem { if p.isRunning { box.timedOut = true; p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        errDone.wait()
        timer.cancel()
        if box.timedOut { return nil }
        return (p.terminationStatus, String(decoding: data, as: UTF8.self), String(decoding: box.err, as: UTF8.self))
    }

    private final class RunBox: @unchecked Sendable {
        var err = Data()
        var timedOut = false
    }

    /// gh's own words for a failure (its last line), else `fallback`.
    nonisolated static func message(_ r: (code: Int32, out: String, err: String), _ fallback: String) -> String {
        let line = r.err.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty }
        return line.map { "\(fallback) gh says: \($0.prefix(300))" } ?? fallback
    }
}
