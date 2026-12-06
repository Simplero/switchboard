import Foundation
import Security
import os

/// Plan usage of the other agents' accounts on this Mac: each Codex login (~/.codex,
/// ~/.codex-NAME), Grok (~/.grok) and Antigravity (agy). The sidebar shows one card per
/// account after the Claude login cards (`ause` in the payload). They are their own list:
/// nothing that loops over the Claude logins (moves, the login with room) sees them.
///
/// Read every 10 minutes off the main thread, and once soon after launch. Only reads the login
/// files, never refreshes or rewrites them: each CLI renews its own token when it runs. A token
/// past its time or refused by the server: the card says so and keeps the last reading.
/// A reading never starts a sign-in: agy runs only when it has a login, never with a way to
/// open the browser, and not again after a refusal until its login changes.
@MainActor
final class SBAgentUsage {
    static let shared = SBAgentUsage()

    nonisolated private static let path = SBPaths.data + "/agent-usage.json"
    /// 10 minutes (checks may set SWITCHBOARD_AGENT_USAGE_EVERY, in seconds).
    private static let every: Double = Double(ProcessInfo.processInfo.environment["SWITCHBOARD_AGENT_USAGE_EVERY"] ?? "") ?? 600
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "switchboard", category: "agent-usage")

    /// Per account id: the card's data ({"n", "pr", "ag", "em", "wk": {"p", "r"}, "h5": {"p", "r"},
    /// "wl", "at", "hist": [[time, %]], "end": {"why": "expired" | "refused", "t"}, "cmd"}).
    private var state: [String: [String: Any]] = [:]
    /// The accounts in card order.
    private var order: [String] = []
    private var writable = false
    private var timer: Timer?
    private var reading = false
    /// A check set the cards (POST /sb/limits {"ause": …}): no read replaces them before this time.
    private var checkUntil: Double = 0

    private var now: Double { Date().timeIntervalSince1970 }

    func start(writable: Bool) {
        guard timer == nil else { return }
        self.writable = writable
        if let saved = SBFiles.readJSON(Self.path) as? [String: Any] {
            for (id, u) in saved { if let u = u as? [String: Any] { state[id] = u } }
            order = state.keys.sorted { Self.rank($0) < Self.rank($1) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { Task { @MainActor in SBAgentUsage.shared.readAll() } }
        timer = Timer.scheduledTimer(withTimeInterval: Self.every, repeats: true) { _ in
            Task { @MainActor in SBAgentUsage.shared.readAll() }
        }
    }

    /// The cards for the pages, in order.
    var cards: [[String: Any]] {
        order.compactMap { id in
            guard var u = state[id] else { return nil }
            u["id"] = id
            return u
        }
    }

    /// For checks: these cards ([{"id", "n", "pr", "ag", "em", "wk", "h5", "hist", "at", "end"}])
    /// instead of the real ones, for 10 minutes.
    func setForCheck(_ list: [[String: Any]]) {
        state = [:]
        order = []
        for var u in list {
            guard let id = u["id"] as? String else { continue }
            u.removeValue(forKey: "id")
            state[id] = u
            order.append(id)
        }
        checkUntil = now + Self.every
        Switchboard.shared.publish()
    }

    private func readAll() {
        guard !reading, now >= checkUntil else { return }
        reading = true
        // agy refused its login at this login stamp: it does not run again until the login changes.
        let agy = state["agy"]
        let held = (agy?["end"] as? [String: Any])?["why"] as? String == "refused" ? (agy?["ls"] as? NSNumber)?.doubleValue : nil
        Task.detached(priority: .utility) {
            let reads = Self.accounts().map { ($0, Self.read($0, heldAt: held)) }
            await MainActor.run { SBAgentUsage.shared.apply(reads) }
        }
    }

    private func apply(_ reads: [(Account, Read)]) {
        reading = false
        guard now >= checkUntil else { return }
        let now = self.now
        var next: [String: [String: Any]] = [:]
        for (a, r) in reads {
            var u = state[a.id] ?? [:]
            u["n"] = a.name(email: r.email ?? u["em"] as? String)
            u["pr"] = a.product
            u["ag"] = a.agent
            u["cmd"] = a.signInCommand
            if let em = r.email { u["em"] = em }
            if let ls = r.stamp { u["ls"] = ls }
            if r.held { next[a.id] = u; continue }
            var hist = ((u["hist"] as? [[Any]]) ?? []).filter { now - (($0.first as? NSNumber)?.doubleValue ?? 0) < 7 * 86400 }
            if let wk = r.wk {
                u["wk"] = wk
                u["h5"] = r.h5 ?? NSNull()
                u["wl"] = r.period
                u["at"] = Int(now)
                u["end"] = NSNull()
                let last = (hist.last?.first as? NSNumber)?.doubleValue ?? 0
                if let p = wk["p"], hist.isEmpty || now - last > 1200 { hist.append([Int(now), p]) }
            } else {
                // An end without a time keeps the time the card already has for it.
                if let end = r.end, end.at != nil || (u["end"] as? [String: Any])?["why"] as? String != end.why {
                    u["end"] = ["why": end.why, "t": end.at.map { Int($0) as Any } ?? NSNull()]
                }
                if let end = r.end { Self.logger.notice("\(a.product, privacy: .public) \(a.home, privacy: .public): sign-in \(end.why, privacy: .public), keeping the last reading") }
                if let e = r.error { Self.logger.notice("\(a.product, privacy: .public) \(a.home, privacy: .public): \(e, privacy: .public)") }
                // A window whose reset time passed since the last read: its number is not known now.
                for w in ["h5", "wk"] {
                    if let rs = (u[w] as? [String: Any])?["r"] as? String, let t = Self.isoDate(rs), t.timeIntervalSince1970 < now { u[w] = NSNull() }
                }
            }
            u["hist"] = hist
            next[a.id] = u
        }
        state = next
        order = reads.map { $0.0.id }
        if writable { let keep = state; SBFiles.queue.async { SBFiles.writeJSON(keep, Self.path) } }
        Switchboard.shared.publish()
    }

    // MARK: The accounts

    struct Account: Sendable {
        /// "codex", "grok" or "agy" (a session's `a`).
        let agent: String
        /// The login's home: ~/.codex-agent1, ~/.grok, ~/.gemini/antigravity-cli.
        let home: String
        /// For agy: the program.
        var bin: String? = nil

        var id: String { agent == "agy" ? "agy" : agent + ":" + home }
        var product: String { agent == "codex" ? "Codex" : agent == "grok" ? "Grok" : "Antigravity" }

        /// "Codex agent1" (~/.codex-agent1), "Codex correli.me" (~/.codex, from its email), "Grok", "agy".
        func name(email: String?) -> String {
            switch agent {
            case "codex":
                let base = (home as NSString).lastPathComponent
                if base.hasPrefix(".codex-") { return "Codex " + String(base.dropFirst(7)) }
                if let email, let at = email.firstIndex(of: "@") { return "Codex " + String(email[email.index(after: at)...]) }
                return "Codex"
            case "grok": return "Grok"
            default: return "agy"
            }
        }

        var signInCommand: String {
            switch agent {
            case "codex": return home == "~/.codex" ? "codex login" : "CODEX_HOME=\(home) codex login"
            case "grok": return "grok login"
            default: return "agy"
            }
        }
    }

    /// Card order: Codex logins (~/.codex first), Grok, agy.
    nonisolated private static func rank(_ id: String) -> String {
        id.hasPrefix("codex:~/.codex-") ? "1" + id : id.hasPrefix("codex:") ? "0" : id.hasPrefix("grok:") ? "2" + id : "3" + id
    }

    /// The accounts this Mac has a login for.
    nonisolated static func accounts() -> [Account] {
        let fm = FileManager.default
        var out: [Account] = []
        let homes = ((try? fm.contentsOfDirectory(atPath: SBPaths.home)) ?? [])
            .filter { $0 == ".codex" || $0.hasPrefix(".codex-") }
            .sorted { $0 == ".codex" ? true : $1 == ".codex" ? false : $0 < $1 }
        for h in homes where codexLogin("~/" + h) != nil { out.append(Account(agent: "codex", home: "~/" + h)) }
        if grokLogin("~/.grok") != nil { out.append(Account(agent: "grok", home: "~/.grok")) }
        let bins = ["/opt/homebrew/bin/agy", "/usr/local/bin/agy", SBPaths.home + "/.local/bin/agy"]
        if let bin = bins.first(where: { fm.isExecutableFile(atPath: $0) }) {
            out.append(Account(agent: "agy", home: "~/.gemini/antigravity-cli", bin: bin))
        }
        return out
    }

    // MARK: Reading

    struct Read {
        var wk: [String: Any]?
        var h5: [String: Any]?
        /// The main window's length in words: "week" (Grok's period may be another).
        var period = "week"
        var email: String?
        /// The token ran out ("expired", when) or the server refused it ("refused").
        var end: (why: String, at: Double?)?
        /// What went wrong, for the log (never a token).
        var error: String?
        /// agy: when its login last changed (`agyLoginStamp`).
        var stamp: Double?
        /// Not read this time (agy, refused at this same login): the card stays as it is.
        var held = false
    }

    /// `heldAt`: the agy login stamp of its last "refused" reading, if that was the last one.
    nonisolated static func read(_ a: Account, heldAt: Double? = nil) -> Read {
        switch a.agent {
        case "codex": return readCodex(a.home)
        case "grok": return readGrok(a.home)
        default: return readAgy(a, heldAt: heldAt)
        }
    }

    /// Codex: GET chatgpt.com/backend-api/wham/usage with the CLI's ChatGPT login. Windows by
    /// their length (5 hours, a week); without one, the first is the 5 hours, the second the week.
    nonisolated static func readCodex(_ home: String) -> Read {
        guard let t = codexLogin(home), let token = t["access_token"] as? String else { return Read(error: "no login") }
        var r = Read()
        let idClaims = (t["id_token"] as? String).flatMap(jwtClaims)
        let claims = jwtClaims(token)
        r.email = (idClaims?["email"] as? String) ?? ((claims?["https://api.openai.com/profile"] as? [String: Any])?["email"] as? String)
        if let exp = (claims?["exp"] as? NSNumber)?.doubleValue, exp < Date().timeIntervalSince1970 {
            r.end = ("expired", exp)
            return r
        }
        var h = ["Authorization": "Bearer " + token, "Accept": "application/json", "User-Agent": "Switchboard"]
        if let acct = t["account_id"] as? String, !acct.isEmpty { h["ChatGPT-Account-Id"] = acct }
        let (status, body) = get("https://chatgpt.com/backend-api/wham/usage", h)
        if status == 401 || status == 403 { r.end = ("refused", Date().timeIntervalSince1970); return r }
        guard status == 200, let d = body else { r.error = "usage HTTP \(status)"; return r }
        if let em = d["email"] as? String, !em.isEmpty { r.email = em }
        let rl = d["rate_limit"] as? [String: Any] ?? [:]
        let now = Date().timeIntervalSince1970
        for (slot, fallback) in [("primary_window", "h5"), ("secondary_window", "wk")] {
            guard let w = rl[slot] as? [String: Any], let pct = (w["used_percent"] as? NSNumber)?.doubleValue else { continue }
            let secs = (w["limit_window_seconds"] as? NSNumber)?.intValue
            let key = secs == 7 * 86400 ? "wk" : secs == 5 * 3600 ? "h5" : secs == nil ? fallback : nil
            guard let key else { continue }
            let reset = (w["reset_at"] as? NSNumber)?.doubleValue ?? (w["reset_after_seconds"] as? NSNumber).map { now + $0.doubleValue }
            let win: [String: Any] = ["p": Int(pct.rounded()), "r": reset.map { iso($0) as Any } ?? NSNull()]
            if key == "wk" { r.wk = win } else { r.h5 = win }
        }
        if r.wk == nil { r.error = "usage has no weekly window" }
        return r
    }

    /// Grok: the weekly pool from cli-chat-proxy.grok.com/v1/billing?format=credits, the call the
    /// Grok CLI makes, with its own login (the auth.x.ai entry of auth.json).
    nonisolated static func readGrok(_ home: String) -> Read {
        guard let e = grokLogin(home), let token = (e["key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return Read(error: "no login") }
        var r = Read()
        r.email = (e["email"] as? String).flatMap { $0.isEmpty ? nil : $0.lowercased() }
        let exp = (jwtClaims(token)?["exp"] as? NSNumber)?.doubleValue
            ?? (e["expires_at"] as? String).flatMap { isoDate($0)?.timeIntervalSince1970 }
        if let exp, exp < Date().timeIntervalSince1970 { r.end = ("expired", exp); return r }
        let h = ["Authorization": "Bearer " + token, "X-XAI-Token-Auth": "xai-grok-cli", "Accept": "application/json", "User-Agent": "Switchboard"]
        let (status, body) = get("https://cli-chat-proxy.grok.com/v1/billing?format=credits", h)
        if status == 401 || status == 403 { r.end = ("refused", Date().timeIntervalSince1970); return r }
        guard status == 200, let d = body else { r.error = "billing HTTP \(status)"; return r }
        guard let w = grokWindow(d) else { r.error = "unreadable billing answer"; return r }
        (r.wk, r.period) = (w.wk, w.period)
        return r
    }

    /// The pool of a Grok billing answer: {"config": {"creditUsagePercent", "currentPeriod": {"type", "end"}}}.
    nonisolated static func grokWindow(_ d: [String: Any]) -> (wk: [String: Any], period: String)? {
        guard let cfg = d["config"] as? [String: Any], let period = cfg["currentPeriod"] as? [String: Any],
              let end = (period["end"] as? String).flatMap(isoDate) else { return nil }
        // Proto JSON leaves out zero values: no creditUsagePercent is 0%.
        let pct = (cfg["creditUsagePercent"] as? NSNumber)?.doubleValue ?? Double(cfg["creditUsagePercent"] as? String ?? "") ?? 0
        let type = (period["type"] as? String ?? "").replacingOccurrences(of: "USAGE_PERIOD_TYPE_", with: "").lowercased()
        let word = type.isEmpty || type == "weekly" ? "week" : type == "monthly" ? "month" : type == "daily" ? "day" : type
        return (["p": Int(min(100, max(0, pct)).rounded()), "r": iso(end.timeIntervalSince1970)], word)
    }

    /// Antigravity: `agy -p /usage --output-format json` (no model turn, about a second). The
    /// "Gemini Models" group has a weekly and a 5-hour bucket with the fraction left.
    ///
    /// agy without a working login starts a Google sign-in and opens it in the browser, from a
    /// background run too. So: no login, no run (the card says signed out). A refused login
    /// (`heldAt` is its stamp) does not run again until the login changes. And agy runs with an
    /// `open` that opens nothing, so a sign-in it starts anyway never reaches the browser.
    nonisolated static func readAgy(_ a: Account, heldAt: Double?) -> Read {
        guard let bin = a.bin else { return Read(error: "agy is not installed") }
        let home = SBPaths.expand(a.home)
        guard let stamp = agyLoginStamp(home) else { return Read(error: "agy's login is not readable now; agy not run", held: true) }
        if stamp == heldAt { return Read(stamp: stamp, held: true) }
        var r = Read()
        r.stamp = stamp
        if stamp == 0 { r.end = ("refused", nil); r.error = "agy is not signed in; agy not run"; return r }
        r.email = agyEmail(home)
        guard let noOpen = agyNoOpen() else { r.error = "no stand-in for open; agy not run"; return r }
        let env = ["HOME": SBPaths.home, "PATH": noOpen.dir + ":/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin", "LANG": "en_US.UTF-8",
                   "AGY_CLI_DISABLE_AUTO_UPDATE": "true"]
        try? FileManager.default.removeItem(atPath: noOpen.called)
        let run = SBBackground.run(bin, ["-p", "/usage", "--output-format", "json"], env: env, timeout: 60)
        if FileManager.default.fileExists(atPath: noOpen.called) {
            // It started a sign-in: the login is there but does not work.
            r.end = ("refused", Date().timeIntervalSince1970)
            r.error = "agy started a sign-in in the browser; Switchboard kept it from opening"
            return r
        }
        guard let out = run else { r.error = "agy did not start"; return r }
        // One JSON object on the last line; log lines may come first.
        let final = SBScreen.lines(out.out).reversed().lazy.compactMap { line -> [String: Any]? in
            guard line.trimmingCharacters(in: .whitespaces).hasPrefix("{"),
                  let j = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], j["status"] != nil else { return nil }
            return j
        }.first
        guard let final else { r.error = "unreadable agy /usage answer (exit \(out.code))"; return r }
        if final["status"] as? String != "SUCCESS" {
            let err = final["error"] as? String ?? ""
            if err.range(of: #"UNAUTHENTICATED|authentication (required|failed)|invalid_grant|not signed in|sign in again"#, options: [.regularExpression, .caseInsensitive]) != nil {
                r.end = ("refused", Date().timeIntervalSince1970)
            } else {
                r.error = "agy /usage: " + String(err.prefix(160))
            }
            return r
        }
        let groups = ((final["command"] as? [String: Any])?["data"] as? [String: Any])?["groups"] as? [[String: Any]] ?? []
        guard let gemini = groups.first(where: { ($0["name"] as? String ?? "").lowercased().contains("gemini") }) else {
            r.error = "agy /usage lists no Gemini limits"; return r
        }
        for b in gemini["buckets"] as? [[String: Any]] ?? [] {
            guard let left = (b["remaining_fraction"] as? NSNumber)?.doubleValue else { continue }
            let win: [String: Any] = ["p": Int(min(100, max(0, (1 - left) * 100)).rounded()), "r": b["reset_time"] ?? NSNull()]
            switch b["window"] as? String { case "weekly": r.wk = win; case "5h": r.h5 = win; default: break }
        }
        if r.wk == nil { r.error = "agy /usage has no weekly Gemini bucket" }
        return r
    }

    // MARK: Login files (read only)

    /// The `tokens` of a Codex home's auth.json, when it has an access token.
    nonisolated static func codexLogin(_ home: String) -> [String: Any]? {
        guard let j = SBFiles.readJSON(SBPaths.expand(home) + "/auth.json") as? [String: Any],
              let t = j["tokens"] as? [String: Any], let a = t["access_token"] as? String, !a.isEmpty else { return nil }
        return t
    }

    /// The login entry of Grok's auth.json: the auth.x.ai one, else the first with a key.
    nonisolated static func grokLogin(_ home: String) -> [String: Any]? {
        guard let j = SBFiles.readJSON(SBPaths.expand(home) + "/auth.json") as? [String: Any] else { return nil }
        let entries = j.filter { (($0.value as? [String: Any])?["key"] as? String ?? "").isEmpty == false }.sorted { $0.key < $1.key }
        return (entries.first { $0.key.contains("auth.x.ai") } ?? entries.first)?.value as? [String: Any]
    }

    /// When agy's login last changed, without starting agy: its token file (on Linux), else the
    /// keychain item agy keeps its Google token in (service "gemini", account "antigravity"; agy
    /// rewrites it at each token refresh). Only the item's attributes, never its secret, and no
    /// keychain prompt. 0: no login. nil: the keychain cannot say now (for example locked).
    nonisolated static func agyLoginStamp(_ home: String) -> Double? {
        if let d = (try? FileManager.default.attributesOfItem(atPath: home + "/antigravity-oauth-token"))?[.modificationDate] as? Date {
            return d.timeIntervalSince1970
        }
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "gemini",
                                kSecAttrAccount as String: "antigravity", kSecReturnAttributes as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne, kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail]
        var item: CFTypeRef?
        switch SecItemCopyMatching(q as CFDictionary, &item) {
        case errSecSuccess:
            let attrs = item as? [String: Any]
            return max(1, ((attrs?[kSecAttrModificationDate as String] ?? attrs?[kSecAttrCreationDate as String]) as? Date)?.timeIntervalSince1970 ?? 1)
        case errSecItemNotFound: return 0
        default: return nil
        }
    }

    /// A folder whose `open` opens nothing and leaves the file `called`, for agy's PATH: agy opens
    /// its sign-in page with the first `open` on its PATH.
    nonisolated static func agyNoOpen() -> (dir: String, called: String)? {
        let dir = SBPaths.data + "/agy-no-open"
        let exe = dir + "/open"
        let script = "#!/bin/sh\n# Switchboard: agy may not open a sign-in page from a background reading.\n: > \"$(dirname \"$0\")/called\"\nexit 0\n"
        if (try? String(contentsOfFile: exe, encoding: .utf8)) != script {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            guard (try? script.write(toFile: exe, atomically: true, encoding: .utf8)) != nil else { return nil }
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe)
        guard FileManager.default.isExecutableFile(atPath: exe) else { return nil }
        return (dir, dir + "/called")
    }

    /// The Google account agy signs in with: its token file when there is one (on Linux), else the
    /// line of its log that names it (on a Mac the token is in the keychain).
    nonisolated static func agyEmail(_ home: String) -> String? {
        if let j = SBFiles.readJSON(home + "/antigravity-oauth-token") as? [String: Any],
           let e = j["id_token_email"] as? String, !e.isEmpty { return e.lowercased() }
        let logs = home + "/log"
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: logs)) ?? []).filter { $0.hasPrefix("cli-") }.sorted().reversed().prefix(5)
        for f in files {
            guard let fh = FileHandle(forReadingAtPath: logs + "/" + f) else { continue }
            let text = String(decoding: fh.readData(ofLength: 1 << 20), as: UTF8.self)
            try? fh.close()
            if let m = text.range(of: #"authenticated successfully as [^\s]+@[^\s]+"#, options: .regularExpression) {
                return String(text[m].split(separator: " ").last ?? "").lowercased()
            }
        }
        return nil
    }

    // MARK: Helpers

    /// The claims of a JWT, unverified (only to read its expiry and email).
    nonisolated static func jwtClaims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b += String(repeating: "=", count: (4 - b.count % 4) % 4)
        guard let d = Data(base64Encoded: b) else { return nil }
        return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    }

    nonisolated static func isoDate(_ s: String) -> Date? {
        ISO8601DateFormatter().date(from: s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression))
    }

    nonisolated static func iso(_ t: Double) -> String {
        ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: t))
    }

    /// A GET that waits for its answer: the status and the JSON body (only for 200).
    nonisolated static func get(_ url: String, _ headers: [String: String]) -> (Int, [String: Any]?) {
        guard let u = URL(string: url) else { return (0, nil) }
        var req = URLRequest(url: u)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.timeoutInterval = 10
        let sem = DispatchSemaphore(value: 0)
        var status = 0
        var body: [String: Any]?
        URLSession.shared.dataTask(with: req) { d, resp, _ in
            status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200, let d { body = try? JSONSerialization.jsonObject(with: d) as? [String: Any] }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 12)
        return (status, body)
    }
}
