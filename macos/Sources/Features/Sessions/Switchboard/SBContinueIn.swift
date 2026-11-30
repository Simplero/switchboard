import Foundation
import GhosttyKit

/// Continue in: the work of a session goes on in a new session of another agent (Claude, Codex,
/// Grok or Antigravity), on the same machine, in the same folder, with the same name.
///
/// 1. The old session's conversation becomes a hand-off file (Markdown): its name, folder, branch
///    and agent, then the conversation (SBConversation.handOff). The file is on the machine where
///    the new session runs, in Switchboard's folder there, never in the work tree:
///    - this Mac: <data folder>/handoffs/<id>.md (~/.config/session-inbox/handoffs)
///    - another machine: ~/.cache/switchboard/handoffs/<id>.md (the helper's folder there)
///    The id is a new one: the new session's key is not known until its agent runs.
/// 2. An old session that works is stopped first (Esc, then Ctrl-C), as the phone's Stop does.
/// 3. The new session starts with one first message: read that file and continue.
/// 4. Once its agent runs and took the first message, the old session goes to the Archive.
///    When the new one does not start, the old one stays as it was and the error shows.
@MainActor
enum SBContinue {
    /// The agents in the order the menus show them.
    static let order = ["claude", "codex", "grok", "agy"]

    static func name(_ kind: String) -> String {
        kind == "claude" ? "Claude" : Switchboard.otherAgents[kind]?.name ?? kind
    }

    /// The sessions that are being handed over now (not twice at once).
    private static var busy = Set<String>()

    /// The agents a machine can start (nil: this Mac): Claude and the agents Switchboard knows
    /// how to start (the same list the phone gets). None on a machine that is not in machines.json.
    static func startable(on machine: String?) -> [String] {
        if let machine, SBMachines.named(machine) == nil { return [] }
        return order.filter { $0 == "claude" || Switchboard.otherAgents[$0] != nil }
    }

    /// The agents this session can continue in: the ones its machine can start, not its own
    /// (another Claude login is Switch login). Empty for a shell, a pin, or a session with no
    /// conversation yet.
    static func targets(_ e: SBEntry?) -> [String] {
        guard let e, let from = e.agent, SBConversation.kinds.contains(from), e.pinned == nil, e.session_id != nil else { return [] }
        return startable(on: e.machine).filter { $0 != from }
    }

    /// The Claude logins in the order the menu shows them: the login with room first.
    static func logins() -> [String] {
        let room = Switchboard.shared.loginWithRoom
        return (room.map { [$0] } ?? []) + SBLogins.dirs.filter { $0 != room }
    }

    struct Result {
        var ok: Bool
        var message: String
        /// The hand-off file (on the machine where the new session runs).
        var file: String? = nil
        /// The new session's terminal and its key once it runs.
        var surface: String? = nil
        var key: String? = nil
        var archived = false

        var json: [String: Any] {
            ["ok": ok, "message": message, "file": file as Any? ?? NSNull(), "surface": surface as Any? ?? NSNull(),
             "key": key as Any? ?? NSNull(), "archived": archived]
        }
    }

    /// Hand session `k` over to a new session of `target` ("claude" with `login`, else codex, grok, agy).
    static func run(_ k: String, to target: String, login: String?, focus: Bool) async -> Result {
        let sb = Switchboard.shared
        guard let e = sb.entry(k) else { return Result(ok: false, message: "Unknown session.") }
        let title = e.name ?? "This session"
        let from = e.agent ?? "claude"
        guard SBConversation.kinds.contains(from) else {
            return Result(ok: false, message: "Only Claude, Codex, Grok and Antigravity sessions can continue in another agent.")
        }
        if target == from {
            return Result(ok: false, message: "“\(title)” is a \(name(from)) session already." + (from == "claude" ? " To use another login, use Switch login." : ""))
        }
        if e.pinned != nil { return Result(ok: false, message: "“\(title)” is pinned. Right-click it and choose Unpin first.") }
        guard let sid = e.session_id else { return Result(ok: false, message: "“\(title)” has no conversation yet, so there is nothing to hand over.") }
        guard startable(on: e.machine).contains(target) else {
            return Result(ok: false, message: "Switchboard cannot start \(name(target)) on \(e.machine ?? "this Mac").")
        }
        var loginDir: String?
        if target == "claude" {
            let d = login ?? logins().first ?? "~/.claude"
            guard SBLogins.dirs.contains(d) else { return Result(ok: false, message: "Unknown login \(d).") }
            loginDir = d
        }
        guard let cwd = e.cwd, !cwd.isEmpty else { return Result(ok: false, message: "Switchboard does not know the folder of “\(title)”.") }
        let machine = SBMachines.named(e.machine)
        if let m = e.machine, machine == nil { return Result(ok: false, message: "“\(title)” ran on \(m), which is no longer in \(SBPaths.tilde(SBMachines.path)).") }
        guard !busy.contains(k) else { return Result(ok: false, message: "“\(title)” is being handed over already.") }
        busy.insert(k)
        defer { busy.remove(k) }
        SessionSwitchLog.line("“\(title)” continues in \(name(target))\(loginDir.map { " (\(SBLogins.short($0)))" } ?? "")")

        // 1. The hand-off file, on the machine where the new session runs.
        // A new session's id is known before its agent writes the file (Codex, Grok and Antigravity
        // write it with the first message): look again for a while when there is nothing yet.
        var read: [SBConversation.Item]?
        for n in 0..<8 {
            read = await conversation(kind: from, sid: sid, machine: machine)
            if read?.contains(where: { $0.role == "you" || $0.role == "ai" }) == true { break }
            if n < 7 { try? await Task.sleep(nanoseconds: 2_000_000_000) }
        }
        guard let items = read, items.contains(where: { $0.role == "you" || $0.role == "ai" }) else {
            let why = read == nil ? "Switchboard did not find the conversation file of “\(title)”"
                                  : "The conversation of “\(title)” has no messages yet"
            return Result(ok: false, message: "\(why), so it did not start a new session. “\(title)” stays as it was.")
        }
        let id = UUID().uuidString.lowercased()
        let text = handOffText(e, items: items, to: target)
        let path: String
        if let m = machine {
            let st = await SBMachines.prepare(m)
            guard st.ok, let home = st.home else { return Result(ok: false, message: st.message.isEmpty ? "\(m.name) does not answer." : st.message) }
            guard let p = await SBMachines.upload(m, Data(text.utf8), name: "handoffs/\(id).md", home: home) else {
                return Result(ok: false, message: "Could not write the hand-off file on \(m.name). “\(title)” stays as it was.")
            }
            path = p
        } else {
            let dir = SBPaths.data + "/handoffs"
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            path = dir + "/\(id).md"
            guard SBFiles.writeAtomic(Data(text.utf8), path) else {
                return Result(ok: false, message: "Could not write the hand-off file \(SBPaths.tilde(path)). “\(title)” stays as it was.")
            }
        }

        // 2. It must not work on while the new session starts.
        if let now = sb.entry(k), now.isOpen, now.screen == "working", let sf = now.surface_id { await stop(k, sf) }

        // 3. The new session: same machine, same folder, same name.
        let prompt = "Read \(path). It is the hand-off from the \(name(from)) session \"\(title)\" in this folder. "
            + "Continue the work from where it stopped. First tell me in 3 lines where it stands."
        let started: (ok: Bool, message: String, surface: String?)
        switch (target, machine) {
        case (_, nil) where e.tmux != nil && SBLocalTmux.available:
            // It ran in tmux on this Mac: the new session does too.
            started = await sb.newLocalTmux(target, login: loginDir ?? "~/.claude", focus: focus, cwd: cwd, prompt: prompt, name: e.name)
        case ("claude", nil):
            started = sb.newClaude(loginDir ?? "~/.claude", focus: focus, cwd: cwd, prompt: prompt, name: e.name)
        case ("claude", let m?):
            started = await sb.newRemoteClaude(m.name, login: loginDir ?? "~/.claude", focus: focus, cwd: cwd, prompt: prompt, name: e.name)
        case (_, nil):
            started = sb.newOtherAgent(target, focus: focus, cwd: cwd, prompt: prompt, name: e.name)
        case (_, let m?):
            started = await sb.newRemoteAgent(target, on: m.name, focus: focus, cwd: cwd, prompt: prompt, name: e.name)
        }
        guard started.ok, let sf = started.surface else {
            return Result(ok: false, message: "The new \(name(target)) session did not start: \(started.message) “\(title)” stays as it was.", file: path)
        }

        // 4. Once it runs and took the first message: the old one goes to the Archive.
        let w = await waitForStart(sf, marker: id, kind: target, machine: machine)
        guard w.ok else {
            SessionSwitchLog.line("“\(title)” did not continue in \(name(target)): \(w.why)")
            return Result(ok: false, message: "The new \(name(target)) session did not start: \(w.why). “\(title)” stays as it was.", file: path, surface: sf)
        }
        let d = sb.done(k)
        sb.publish()
        return Result(ok: true, message: d.0 ? "“\(title)” continues in \(name(target)). The old session is in the Archive."
                                             : "“\(title)” continues in \(name(target)), but the old session did not go to the Archive: \(d.1)",
                      file: path, surface: sf, key: w.key, archived: d.0)
    }

    // MARK: The pieces

    /// The conversation of a session, read further back than the phone reads it: its file here,
    /// or for a session on another machine its file there (a Claude conversation also here, when
    /// it was synced). `long`: from further back (the hand-off). Read off the main thread.
    private static func conversation(kind: String, sid: String, machine: SBMachines.Machine?, long: Bool = true) async -> [SBConversation.Item]? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                var reader: SBConversation.Reader?
                if let m = machine, let p = SBConversation.remoteFile(m, kind: kind, sid: sid) {
                    reader = SBConversation.Reader(path: p, kind: kind, machine: m, long: long)
                } else if machine == nil || kind == "claude", let p = SBConversation.localFile(kind: kind, sid: sid) {
                    reader = SBConversation.Reader(path: p, kind: kind, long: long)
                }
                cont.resume(returning: reader?.start())
            }
        }
    }

    /// The hand-off file: who it comes from and where it works, then the conversation.
    static func handOffText(_ e: SBEntry, items: [SBConversation.Item], to target: String) -> String {
        let from = e.agent ?? "claude"
        let title = e.name ?? "Session"
        let conv = SBConversation.handOff(items, agent: name(from))
        let when = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime])
        var lines = [
            "# Hand-off: \(title)",
            "",
            "The work of the \(name(from)) session \"\(title)\" until now. It continues in a new \(name(target)) session in the same folder.",
            "",
            "- Session: \(title)",
            "- Folder: `\(e.cwd ?? "?")`",
            "- Machine: \(e.machine ?? "this Mac")",
        ]
        if let b = e.branch, !b.isEmpty { lines.append("- Branch: `\(b)`") }
        lines.append("- From: \(name(from))" + (e.session_id.map { " (conversation `\($0)`)" } ?? ""))
        lines.append("- Written: \(when)")
        lines += [
            "",
            "## Conversation",
            "",
            "Every message of the user is here in full, also the \(name(from)) messages. Each tool call is one line."
                + (conv.cut ? " The conversation was too long: older parts are left out where it says so." : ""),
            "",
            conv.text,
            "",
        ]
        return lines.joined(separator: "\n")
    }

    /// Stop the old agent's turn as the phone's Stop does: Esc, then Ctrl-C when it still works.
    private static func stop(_ k: String, _ sf: String) async {
        for key in ["\\x1b", "\\x03"] {
            guard let s = SessionsAPI.surface(id: sf)?.surface else { return }
            let action = "text:" + key
            _ = ghostty_surface_binding_action(s, action, UInt(action.utf8.count))
            for _ in 0..<12 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Switchboard.shared.entry(k)?.screen != "working" { return }
            }
        }
    }

    /// Wait until the new session's agent runs and took the first message: it works, or its
    /// screen or its conversation shows the hand-off file. At most 2 minutes.
    private static func waitForStart(_ sf: String, marker: String, kind: String, machine: SBMachines.Machine?) async
        -> (ok: Bool, why: String, key: String?) {
        let start = Date()
        var lookedAt = 0.0
        while Date().timeIntervalSince(start) < 120 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let e = Switchboard.shared.reg.sessions.values.first { $0.surface_id == sf }
            if SessionsAPI.surface(id: sf) == nil && e?.isOpen != true { return (false, "its terminal closed", nil) }
            guard let e, e.isOpen else { continue }
            if e.screen == "working" { return (true, "", e.key) }
            if let t = SessionsAPI.activeText(sf), t.filter({ !$0.isWhitespace && $0 != "│" }).contains(marker) { return (true, "", e.key) }
            // Its conversation, every 5 s (over ssh for a session there).
            let waited = Date().timeIntervalSince(start)
            if let sid = e.session_id, waited - lookedAt >= 5 {
                lookedAt = waited
                let items = await conversation(kind: kind, sid: sid, machine: machine, long: false)
                if items?.contains(where: { $0.role == "you" && $0.text.contains(marker) }) == true {
                    return (true, "", Switchboard.shared.reg.sessions.values.first { $0.surface_id == sf }?.key ?? e.key)
                }
            }
        }
        return (false, "its agent did not take the first message within 2 minutes", nil)
    }
}
