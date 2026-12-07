import AppKit
import Foundation

/// Phone alerts: a session that is blocked sends one alert to the Switchboard iPhone app through
/// Simplero (POST /api/mobile/v1/switchboard/alerts), and the alert goes away on the phone when
/// the block ends (DELETE …/alerts/<id>).
///
/// - "approval": it waits for your OK (the orange strip), for 20 s.
/// - "signed_out": its screen shows Claude's sign-in error for 60 s (it did not move to a login
///   that works).
/// - "limit": its screen shows Claude's plan-limit line for 60 s (it did not move).
/// - Nothing is sent while you are at the Mac on that session: it is in front, Switchboard is the
///   active app, and the keyboard or mouse was used in the last 30 s. A session on another
///   machine counts too (its terminal is here).
/// - Only with the Phone Link sign-in. Failures go to the switch log, never a dialog.
@MainActor
final class SBAlerts {
    static let shared = SBAlerts()

    /// A blocked period of one session.
    private struct Block {
        let id = UUID().uuidString.lowercased()
        let kind: String
        let since: Double
        /// For an approval: what it waits to run. Another one is another block.
        let detail: String
        var title = ""
        var body = ""
        var sending = false
        var sent = false
        var retryAt: Double = 0
        var problem: String?
    }

    private var blocks: [String: Block] = [:]
    /// Alerts that ended while Simplero still had the POST: dismissed when it answers.
    private var endedWhileSending = Set<String>()
    /// The last sends and dismisses, for checks.
    private var log: [[String: Any]] = []
    private var lookedAt: Double = 0

    private var approvalAfter: Double = 20
    private var stuckAfter: Double = 60
    static let presentWithin: Double = 30
    /// For checks: you count as at the Mac (true) or away (false); nil: the real test.
    private var atMacForCheck: Bool?

    private var now: Double { Date().timeIntervalSince1970 }

    // MARK: Each scan

    func tick() {
        guard now - lookedAt >= 3 else { return }
        lookedAt = now
        let sb = Switchboard.shared
        var open = Set<String>()
        for (k, e) in sb.reg.sessions where e.isOpen && e.agent != nil && e.agent != "shell" {
            open.insert(k)
            let found = blockOf(e, sb)
            if let old = blocks[k], found == nil || old.kind != found!.kind || old.detail != found!.detail {
                end(k, old)
            }
            guard let found else { continue }
            if blocks[k] == nil { blocks[k] = Block(kind: found.kind, since: now, detail: found.detail) }
            guard var b = blocks[k], !b.sent, !b.sending else { continue }
            b.title = e.name.flatMap { $0.isEmpty ? nil : $0 } ?? "A session"
            b.body = found.body
            blocks[k] = b
            guard now - b.since >= (b.kind == "approval" ? approvalAfter : stuckAfter), now >= b.retryAt,
                  !atMac(e), let key = SBAccount.shared.currentKey else { continue }
            send(k, b, key: key)
        }
        for (k, b) in blocks where !open.contains(k) { end(k, b) }
    }

    /// What blocks the session now, if anything.
    private func blockOf(_ e: SBEntry, _ sb: Switchboard) -> (kind: String, detail: String, body: String)? {
        guard let sf = e.surface_id else { return nil }
        if sb.stateOf(e) == "permission" {
            let what = SessionsAPI.activeText(sf).flatMap(Self.waitsFor) ?? ""
            return ("approval", what, what.isEmpty ? "Waiting for your OK" : what)
        }
        guard e.agent == "claude", e.screen != "working", let screen = SessionsAPI.activeText(sf) else { return nil }
        let d = SBLogins.norm(e.login_dir)
        let here = e.machine == nil
        // On this Mac the login must count as signed out or almost out too: an old error in a
        // resumed conversation does not block it.
        if SBScreen.loginFailed(screen), !here || sb.signedOutSince(d) != nil {
            return ("signed_out", "", Self.signedOutBody(SBLogins.short(e.login_dir), machine: e.machine))
        }
        if SBScreen.hitLimit(screen), !here || sb.usePct(d, "wk") == nil || sb.fullLogins.contains(d) {
            var body = sb.loginWithRoom == nil || !here ? "Out of plan use, and no other login has room."
                : "Out of plan use, and it did not move to another login."
            if let r = resets(d, here: here, screen) { body += " It resets \(r)." }
            return ("limit", "", body)
        }
        return nil
    }

    /// What the phone says when a session stops because its login is signed out: which login,
    /// on which machine, and the step that fixes it. On another machine (om01) only /login in
    /// that session signs it in again; on this Mac, Sign in again above the pins does it.
    static func signedOutBody(_ login: String, machine: String?) -> String {
        if let m = machine {
            return "\(login) is signed out on \(m). To fix it, at the Mac open this session, type /login and finish the sign-in in the browser."
        }
        let mac = Host.current().localizedName ?? "this Mac"
        return "\(login) is signed out on \(mac). To fix it, at the Mac click Sign in again above the pins, then finish the sign-in in the browser."
    }

    /// You are at the Mac on this session.
    private func atMac(_ e: SBEntry) -> Bool {
        if let x = atMacForCheck { return x }
        guard NSApp.isActive, let sf = e.surface_id, sf == SessionsStore.shared.focusedSurfaceID else { return false }
        return Self.idleSeconds() < Self.presentWithin
    }

    /// Seconds since the last key, click, scroll or mouse move.
    static func idleSeconds() -> Double {
        let types: [CGEventType] = [.keyDown, .flagsChanged, .mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .scrollWheel]
        return types.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? .infinity
    }

    // MARK: Simplero

    private func send(_ k: String, _ b: Block, key: String) {
        blocks[k]?.sending = true
        let body: [String: Any] = ["id": b.id, "title": b.title, "body": b.body, "kind": b.kind, "mac": SBAccount.machineID, "k": k]
        var req = SBAccount.request("switchboard/alerts", key: key)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        Task { @MainActor in
            let (status, j) = await Self.call(req)
            let ok = (200..<300).contains(status)
            self.note("send", b, k, status: status, sent: (j["sent"] as? NSNumber)?.intValue)
            if self.endedWhileSending.remove(b.id) != nil {
                if ok { self.dismiss(b, k) }
                return
            }
            guard self.blocks[k]?.id == b.id else { return }
            self.blocks[k]?.sending = false
            if ok {
                self.blocks[k]?.sent = true
                self.blocks[k]?.problem = nil
                SessionSwitchLog.line("Phone alert for “\(b.title)” (\(b.kind)): sent to \((j["sent"] as? NSNumber)?.intValue ?? 0) phone(s)")
            } else {
                // Try again in 2 minutes; the same problem is logged once.
                let why = Self.problem(status)
                self.blocks[k]?.retryAt = self.now + 120
                if self.blocks[k]?.problem != why { SessionSwitchLog.line("Phone alert for “\(b.title)” not sent: \(why)") }
                self.blocks[k]?.problem = why
            }
        }
    }

    /// The block ended: the phone removes the alert it showed.
    private func end(_ k: String, _ b: Block) {
        blocks[k] = nil
        if b.sending { endedWhileSending.insert(b.id) } else if b.sent { dismiss(b, k) }
    }

    private func dismiss(_ b: Block, _ k: String) {
        guard let key = SBAccount.shared.currentKey else { return }
        var req = SBAccount.request("switchboard/alerts/\(b.id)", key: key)
        req.httpMethod = "DELETE"
        Task { @MainActor in
            let (status, _) = await Self.call(req)
            self.note("dismiss", b, k, status: status, sent: nil)
            if !(200..<300).contains(status) {
                SessionSwitchLog.line("Phone alert for “\(b.title)” not taken off the phone: \(Self.problem(status))")
            }
        }
    }

    /// The HTTP status (0: no answer) and the JSON answer.
    private static func call(_ req: URLRequest) async -> (Int, [String: Any]) {
        guard let answer = try? await URLSession.shared.data(for: req) else { return (0, [:]) }
        let (data, response) = answer
        let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, j)
    }

    private static func problem(_ status: Int) -> String {
        switch status {
        case 0: return "Simplero did not answer"
        case 401, 403: return "Simplero no longer accepts this Mac's sign-in"
        case 404: return "Simplero cannot send phone alerts yet (its update is not live)"
        case 429: return "more than 60 alerts this hour"
        default: return "Simplero answered \(status)"
        }
    }

    private func note(_ what: String, _ b: Block, _ k: String, status: Int, sent: Int?) {
        var row: [String: Any] = ["at": Int(now), "do": what, "id": b.id, "k": k, "kind": b.kind, "status": status]
        if what == "send" { row["title"] = b.title; row["body"] = b.body }
        if let sent { row["sent"] = sent }
        log.append(row)
        if log.count > 50 { log.removeFirst(log.count - 50) }
    }

    // MARK: What the screen says

    /// What a permission question waits for: the command it wants to run, or Claude's question
    /// when it names the file ("Do you want to make this edit to app.rb?").
    static func waitsFor(_ screen: String) -> String? {
        let ls = SBScreen.lines(screen).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "│ \t")) }
        guard let q = ls.lastIndex(where: { $0.hasPrefix("Do you want to") }) else { return nil }
        if let h = ls[..<q].lastIndex(where: { $0 == "Bash command" }),
           let cmd = ls[(h + 1)..<q].first(where: { !$0.isEmpty }) {
            return "Waits to run: " + String(cmd.prefix(120))
        }
        return ls[q].hasPrefix("Do you want to proceed") ? nil : String(ls[q].prefix(140))
    }

    /// When the plan use comes back: the usage read's reset time, else the time on Claude's line
    /// ("resets 5pm (America/Los_Angeles)").
    private func resets(_ d: String, here: Bool, _ screen: String) -> String? {
        let sb = Switchboard.shared
        if here, let at = sb.resetsAt(d, (sb.usePct(d, "wk") ?? 0) >= Switchboard.loginFullAt ? "wk" : "h5"), at.timeIntervalSinceNow > 0 {
            let f = DateFormatter()
            f.dateFormat = Calendar.current.isDateInToday(at) ? "'at' h:mm a" : "EEEE 'at' h:mm a"
            return f.string(from: at)
        }
        let line = SBScreen.lastLines(screen).last { $0.lowercased().contains("resets ") } ?? ""
        guard let r = line.range(of: #"resets [^·(\n]+"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return String(line[r].dropFirst("resets ".count)).trimmingCharacters(in: .whitespaces)
    }

    // MARK: Checks (/sb/alerts)

    func checkInfo() -> [String: Any] {
        let sb = Switchboard.shared
        let signedIn = SBAccount.shared.currentKey != nil
        var rows: [[String: Any]] = []
        for (k, e) in sb.reg.sessions where e.isOpen && e.agent != nil && e.agent != "shell" {
            var r: [String: Any] = ["k": k, "n": e.name ?? "", "st": sb.stateOf(e), "at_mac": atMac(e)]
            if let b = blocks[k] {
                r["blocked"] = b.kind
                r["for"] = Int(now - b.since)
                r["id"] = b.id
                r["title"] = b.title
                r["body"] = b.body
                r["sent"] = b.sent
                let wait = b.kind == "approval" ? approvalAfter : stuckAfter
                r["why_not"] = b.sent ? NSNull() : b.sending ? "sending" : !signedIn ? "no Phone Link sign-in"
                    : now - b.since < wait ? "waits \(Int(wait)) s" : atMac(e) ? "you are at the Mac" : (b.problem ?? "next look")
            } else {
                r["blocked"] = NSNull()
            }
            rows.append(r)
        }
        return ["signed_in": signedIn, "server": SBAccount.server, "mac": SBAccount.machineID,
                "after": ["approval": approvalAfter, "stuck": stuckAfter], "at_mac": (atMacForCheck as Any?) ?? NSNull(),
                "idle": Int(min(Self.idleSeconds(), 1e6)), "sessions": rows, "log": log]
    }

    func setForCheck(_ j: [String: Any]) {
        if let a = j["after"] as? [String: Any] {
            if let x = (a["approval"] as? NSNumber)?.doubleValue { approvalAfter = x }
            if let x = (a["stuck"] as? NSNumber)?.doubleValue { stuckAfter = x }
        }
        if j.keys.contains("at_mac") { atMacForCheck = j["at_mac"] as? Bool }
        if j["reset"] as? Bool == true { log = [] }
        lookedAt = 0
    }
}
