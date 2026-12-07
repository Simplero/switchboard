import Foundation

/// A place in a conversation: one of Calvin's messages, the start of a turn. The panel opens
/// that turn (his ask and the agent's answer) from it.
struct SBMsgRef: Codable, Equatable {
    /// The message's uuid in the transcript.
    var u: String
    var at: Double
    /// Where its line starts in the transcript file (a quick way back to it).
    var off: Int
}

/// One piece of work in a session. It keeps its id from one reading of the conversation to
/// the next, so it never drops out of the list or changes its name.
struct SBTopic: Codable, Equatable {
    var id: String
    var title: String
    /// The model's reading: "working", "you" (waits for Calvin), "done" or "later".
    var state: String
    var status: String?
    var links: [String]
    /// Where it came up first, and the latest turn about it.
    var first: SBMsgRef?
    var last: SBMsgRef?
    /// When it was first in the list.
    var at: Double
    /// Other sessions the log says took this work over (names Switchboard knows, checked).
    var to: [String]? = nil
}

/// Work the agent sent to another Switchboard session (`switchboard send NAME …` or
/// `switchboard new … --name NAME …`), found in the transcript, not by the model.
struct SBMove: Codable, Equatable {
    /// The tool call's id (and the command's place in it).
    var id: String
    /// "send" or "new".
    var kind: String
    /// The other session's name (or key).
    var name: String
    /// The start of what it sent.
    var text: String
    /// The turn it happened in.
    var ref: SBMsgRef
    /// The topic it hands over (set once, then kept).
    var topic: String?
}

/// The topics of a session: read from its transcript with the topics it already has, so a
/// new reading only adds topics and changes their state. Nothing here changes a transcript.
enum SBTopics {
    /// One message of the log the model reads: Calvin's or the agent's text (tool calls left out).
    struct Msg {
        /// Its number in the log, from 1. The model cites it.
        var n: Int
        var you: Bool
        var text: String
        var ref: SBMsgRef
        /// The turn it belongs to (Calvin's message that started it).
        var turn: SBMsgRef?
        /// An agent message the agent wrote by itself, after a helper (a sub-agent, a background
        /// command) finished: what finished ("Agent \"Build X\" finished"). Its report is often
        /// where work is said to be done, so it is its own message, not the end of the one before.
        var after: String? = nil
    }

    /// How `scan` and `log` cut the conversation into messages. A brief read with another one
    /// numbers its messages differently: the next reading reads the whole log again (keeping
    /// its topics). 2: a turn a finished helper started is its own message, Calvin's messages
    /// typed during a turn are in, and a message may be longer.
    static let logVersion = 2

    struct Scan {
        var msgs: [Msg] = []
        /// The latest summary Claude wrote when it compacted the conversation.
        var summary: String?
        var moves: [SBMove] = []
    }

    // MARK: Reading the transcript

    private static let reminderRE = try! NSRegularExpression(pattern: #"<system-reminder>[\s\S]*?</system-reminder>"#)
    private static let pastedRE = try! NSRegularExpression(pattern: #"</?pasted_content[^>]*>"#)

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// Each line of a file with where it starts. Reading stops when `body` says so.
    static func lines(_ path: String, from: Int = 0, max: Int = .max, _ body: (Data, Int) -> Bool) {
        guard let fh = FileHandle(forReadingAtPath: path) else { return }
        defer { try? fh.close() }
        try? fh.seek(toOffset: UInt64(from))
        var carry = Data()
        var off = from
        var read = 0
        while read < max {
            let chunk = fh.readData(ofLength: 4 << 20)
            if chunk.isEmpty { break }
            read += chunk.count
            carry.append(chunk)
            var start = carry.startIndex
            while let nl = carry[start...].firstIndex(of: 0x0A) {
                let line = carry[start..<nl]
                let at = off
                off += line.count + 1
                start = carry.index(after: nl)
                if !line.isEmpty, !body(Data(line), at) { return }
            }
            carry = Data(carry[start...])
        }
        if !carry.isEmpty, read < max { _ = body(carry, off) }
    }

    /// Calvin's text in a user line, as he typed it; nil for what the app, a hook or a
    /// sub-agent added.
    private static func youText(_ j: [String: Any]) -> String? {
        if j["isMeta"] as? Bool == true || j["isVisibleInTranscriptOnly"] as? Bool == true { return nil }
        if let kind = (j["origin"] as? [String: Any])?["kind"] as? String, kind != "human" { return nil }
        let content = (j["message"] as? [String: Any])?["content"]
        var texts: [String] = []
        if let s = content as? String { texts = [s] }
        else if let parts = content as? [[String: Any]] {
            texts = parts.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
        }
        let shown = texts.compactMap { t -> String? in
            guard let s = SBConversation.Reader.typed(t), !s.note else { return nil }
            return s.text
        }
        guard !shown.isEmpty else { return nil }
        var t = shown.joined(separator: "\n\n")
        t = pastedRE.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "")
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// A turn the app started without Calvin (a sub-agent or a background command finished):
    /// what finished, from the notification's summary; nil for Calvin's lines, tool results and
    /// what the app or a hook added inside a turn.
    private static func startedBy(_ j: [String: Any]) -> String? {
        guard j["isMeta"] as? Bool != true, let kind = (j["origin"] as? [String: Any])?["kind"] as? String, kind != "human" else { return nil }
        let content = (j["message"] as? [String: Any])?["content"]
        var texts: [String] = []
        if let s = content as? String { texts = [s] }
        else if let parts = content as? [[String: Any]] {
            if parts.contains(where: { $0["type"] as? String == "tool_result" }) { return nil }
            texts = parts.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
        }
        let t = texts.joined(separator: "\n")
        let said = SBConversation.Reader.between(t, "<summary>", "</summary>")
            .map { $0.split(whereSeparator: \.isNewline).joined(separator: " ") }
        return String((said?.isEmpty == false ? said! : "a helper finished").prefix(120))
    }

    /// Calvin's message typed while the agent was working (Claude Code puts it into the running
    /// turn as a "queued_command" attachment); nil for every other attachment.
    private static func queuedText(_ j: [String: Any]) -> String? {
        guard let a = j["attachment"] as? [String: Any], a["type"] as? String == "queued_command" else { return nil }
        if let kind = (a["origin"] as? [String: Any])?["kind"] as? String, kind != "human" { return nil }
        if let mode = a["commandMode"] as? String, mode != "prompt" { return nil }
        var texts: [String] = []
        if let s = a["prompt"] as? String { texts = [s] }
        else if let parts = a["prompt"] as? [[String: Any]] {
            texts = parts.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
        }
        let shown = texts.compactMap { t -> String? in
            guard let s = SBConversation.Reader.typed(t), !s.note else { return nil }
            return s.text
        }
        var t = shown.joined(separator: "\n\n")
        t = pastedRE.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "")
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// The whole conversation: every message of Calvin and the agent with its number, and the
    /// work sent to other sessions. A turn that a finished helper started is a message of its
    /// own (marked `after`); Calvin's messages typed during a turn are in too (in that turn).
    static func scan(_ path: String) -> Scan? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        var s = Scan()
        var turn: SBMsgRef?
        /// A helper finished and started a turn: the agent's next text is a new message.
        var started: String?
        /// Files the agent wrote (a brief it then sends with `- < file`): path → text.
        var files: [String: String] = [:]
        /// Moves whose command has not answered yet: tool use id → indexes in s.moves.
        var pending: [String: [Int]] = [:]
        lines(path) { line, off in
            // Request logs and bookkeeping lines are skipped without decoding them; of the
            // attachments, only Calvin's messages typed during a turn are read.
            guard line.starts(with: Data(#"{"parentUuid""#.utf8)) || line.starts(with: Data(#"{"type":"user""#.utf8))
                    || line.starts(with: Data(#"{"type":"assistant""#.utf8)) else { return true }
            if line.range(of: Data(#""attachment":{"#.utf8)) != nil && line.range(of: Data(#""queued_command""#.utf8)) == nil { return true }
            guard let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  j["isSidechain"] as? Bool != true, let type = j["type"] as? String,
                  type == "user" || type == "assistant" || type == "attachment" else { return true }
            let uuid = j["uuid"] as? String ?? ""
            let at = (j["timestamp"] as? String).flatMap { iso.date(from: $0)?.timeIntervalSince1970 } ?? 0
            let ref = SBMsgRef(u: uuid, at: at, off: off)
            let content = (j["message"] as? [String: Any])?["content"]
            if type == "attachment" {
                // It belongs to the turn that runs (the panel opens that turn for it).
                guard let t = queuedText(j) else { return true }
                started = nil
                s.msgs.append(Msg(n: s.msgs.count + 1, you: true, text: t, ref: ref, turn: turn ?? ref))
                return true
            }
            if type == "user" {
                if j["isCompactSummary"] as? Bool == true {
                    var t = (content as? String) ?? ((content as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n") ?? "")
                    t = reminderRE.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "")
                    s.summary = t
                    return true
                }
                // A move whose command failed did not move anything.
                for b in content as? [[String: Any]] ?? [] where b["type"] as? String == "tool_result" {
                    guard let id = b["tool_use_id"] as? String, let ix = pending.removeValue(forKey: id) else { continue }
                    let out = SBConversation.Reader.resultText(b["content"])
                    if b["is_error"] as? Bool == true || out.contains("switchboard: ") {
                        for i in ix { s.moves[i].name = "" }
                    }
                }
                guard let t = youText(j) else {
                    if let by = startedBy(j) { started = by }
                    return true
                }
                turn = ref
                started = nil
                s.msgs.append(Msg(n: s.msgs.count + 1, you: true, text: t, ref: ref, turn: ref))
                return true
            }
            for b in content as? [[String: Any]] ?? [] {
                switch b["type"] as? String {
                case "text":
                    let t = (b["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !t.isEmpty, t != "(no content)" else { continue }
                    if started == nil, let last = s.msgs.last, !last.you { s.msgs[s.msgs.count - 1].text += "\n" + t }
                    else {
                        // A turn a helper started keeps pointing at Calvin's last ask: the panel opens
                        // that turn, which runs on to this report.
                        s.msgs.append(Msg(n: s.msgs.count + 1, you: false, text: t, ref: ref, turn: turn, after: started))
                        started = nil
                    }
                case "tool_use":
                    let input = b["input"] as? [String: Any] ?? [:]
                    let id = b["id"] as? String ?? UUID().uuidString
                    switch b["name"] as? String {
                    case "Write":
                        if let p = input["file_path"] as? String, let c = input["content"] as? String { files[p] = c }
                    case "Bash":
                        guard let cmd = input["command"] as? String, cmd.contains("switchboard") || cmd.contains("<<") else { continue }
                        for (n, m) in moves(in: cmd, files: &files).enumerated() {
                            pending[id, default: []].append(s.moves.count)
                            s.moves.append(SBMove(id: "\(id)#\(n)", kind: m.kind, name: m.name, text: m.text, ref: turn ?? ref))
                        }
                    default:
                        break
                    }
                default:
                    continue
                }
            }
            return true
        }
        s.moves.removeAll { $0.name.isEmpty }
        return s
    }

    // MARK: Work sent to other sessions

    private static let heredocRE = try! NSRegularExpression(pattern: #"<<-?\s*(['"]?)([A-Za-z_][A-Za-z0-9_]*)\1([^\n]*)\n([\s\S]*?)\n[ \t]*\2[ \t]*(?=\n|$)"#)
    private static let catToRE = try! NSRegularExpression(pattern: #"cat\s*>\s*(['"]?)([^\s'"<>|;&]+)\1\s*$"#)
    private static let callRE = try! NSRegularExpression(pattern: #"(?:^|[\s;&|(`])switchboard\s+(send|new)\s"#)
    private static let nameRE = try! NSRegularExpression(pattern: #"^[A-Za-z0-9][A-Za-z0-9._:@-]{1,79}$"#)

    /// The `switchboard send` and `switchboard new` calls in one shell command: which session,
    /// and the start of the message. A heredoc the command writes to a file is kept in `files`,
    /// so a later `- < file` finds its text.
    static func moves(in command: String, files: inout [String: String]) -> [(kind: String, name: String, text: String)] {
        // Heredoc bodies: their text is never a command. Each is replaced by a mark (\u{1}N\u{1})
        // that says where its body went, so a `switchboard send … - <<EOF` finds its message.
        var bodies: [String] = []
        var cmd = ""
        var rest = command
        while let m = heredocRE.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest)),
              let whole = Range(m.range, in: rest), let tail = Range(m.range(at: 3), in: rest),
              let body = Range(m.range(at: 4), in: rest) {
            let head = String(rest[..<whole.lowerBound])
            // `cat > path <<EOF`: the file gets the body.
            let line = head.components(separatedBy: "\n").last ?? head
            if let c = catToRE.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               let p = Range(c.range(at: 2), in: line) {
                files[String(line[p])] = String(rest[body])
            }
            cmd += head + "<<\u{1}\(bodies.count)\u{1}" + rest[tail] + "\n"
            bodies.append(String(rest[body]))
            rest = String(rest[whole.upperBound...])
        }
        cmd += rest
        guard cmd.contains("switchboard") else { return [] }
        let joined = cmd.replacingOccurrences(of: "\\\n", with: " ")
        var out: [(String, String, String)] = []
        for m in callRE.matches(in: joined, range: NSRange(joined.startIndex..., in: joined)) {
            guard let kr = Range(m.range(at: 1), in: joined), let whole = Range(m.range, in: joined) else { continue }
            let kind = String(joined[kr])
            let words = shellWords(String(joined[whole.upperBound...]))
            var name: String?
            var message: String?
            var stdin: String?
            var i = 0
            var args: [String] = []
            while i < words.count {
                let w = words[i]
                if w == "<", i + 1 < words.count {
                    let p = words[i + 1]
                    if p.hasPrefix("<<\u{1}") || p.hasPrefix("\u{1}") {
                        let n = Int(p.trimmingCharacters(in: CharacterSet(charactersIn: "<\u{1}"))) ?? -1
                        if bodies.indices.contains(n) { stdin = bodies[n] }
                    } else {
                        stdin = files[p] ?? (try? String(contentsOfFile: p, encoding: .utf8))
                    }
                    i += 2
                    continue
                }
                if w.hasPrefix("<<\u{1}") {
                    let n = Int(w.trimmingCharacters(in: CharacterSet(charactersIn: "<\u{1}"))) ?? -1
                    if bodies.indices.contains(n) { stdin = bodies[n] }
                    i += 1
                    continue
                }
                if kind == "new", w.hasPrefix("--") {
                    let opt = String(w.dropFirst(2))
                    if let eq = opt.firstIndex(of: "=") {
                        if opt[..<eq] == "name" { name = String(opt[opt.index(after: eq)...]) }
                    } else if ["machine", "dir", "agent", "login", "name", "column", "via", "caller-session", "caller-claude"].contains(opt), i + 1 < words.count {
                        if opt == "name" { name = words[i + 1] }
                        i += 1
                    } else if opt == "slot", i + 1 < words.count, Int(words[i + 1]) != nil {
                        i += 1
                    }
                    i += 1
                    continue
                }
                if w.hasPrefix("--") { i += 1; continue }
                args.append(w)
                i += 1
            }
            if kind == "send" {
                name = args.first
                message = args.count > 1 ? args[1] : nil
            } else {
                message = args.first
            }
            if message == "-" || message == nil { message = stdin }
            guard let n = name, n != "-", !["NAME", "KEY", "NAME|KEY"].contains(n),
                  nameRE.firstMatch(in: n, range: NSRange(n.startIndex..., in: n)) != nil else { continue }
            let text = (message ?? "").split(whereSeparator: \.isNewline).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            out.append((kind, n, String(text.prefix(300))))
        }
        return out
    }

    /// The words of a shell command up to its end (`|`, `;`, `&&`, a newline), with quotes taken
    /// off. `<` is its own word; `2>&1` and `>` with its file are left out.
    static func shellWords(_ s: String) -> [String] {
        var words: [String] = []
        var cur = ""
        var has = false
        var quote: Character?
        let it = Array(s)
        var i = 0
        func push() { if has { words.append(cur) }; cur = ""; has = false }
        while i < it.count {
            let c = it[i]
            if let q = quote {
                if c == q { quote = nil }
                else if c == "\\", q == "\"", i + 1 < it.count, "\"\\$`".contains(it[i + 1]) { cur.append(it[i + 1]); i += 1 }
                else { cur.append(c) }
                i += 1
                continue
            }
            switch c {
            case "'", "\"":
                quote = c
                has = true
            case "\\":
                if i + 1 < it.count { cur.append(it[i + 1]); has = true; i += 1 }
            case " ", "\t":
                push()
            case "\n", ";", "|", "&", ")":
                // 2>&1 is not the end of the command.
                if c == "&", cur.hasSuffix(">") { cur = ""; has = false; break }
                push()
                return words
            case "<":
                push()
                if i + 1 < it.count, it[i + 1] == "<" {
                    // A heredoc mark: <<\u{1}N\u{1}
                    var j = i + 2
                    var mark = "<<"
                    while j < it.count, it[j] != " ", it[j] != "\n" { mark.append(it[j]); j += 1 }
                    words.append(mark)
                    i = j
                    continue
                }
                words.append("<")
            case ">":
                // Output goes to a file: skip it and its file.
                cur = ""; has = false
                var j = i + 1
                if j < it.count, it[j] == "&" { j += 2 } else {
                    while j < it.count, it[j] == " " { j += 1 }
                    while j < it.count, !" \n;|&".contains(it[j]) { j += 1 }
                }
                i = j
                continue
            default:
                cur.append(c)
                has = true
            }
            i += 1
        }
        push()
        return words
    }

    // MARK: The prompt

    static let prompt = """
    You keep the topic list of a coding-agent session up to date. Calvin runs many sessions at
    once. He starts something, forgets it, and later cannot remember what the session was about,
    what was never finished, or where in the conversation a thing was talked about. The list must
    stay stable: a topic keeps its id and its name, so he finds it again.

    You get the topics the list has now, the work the agent sent to other Switchboard sessions
    (found in the log), and the log: Calvin's messages and the agent's replies, each with its
    number [#12] (tool calls are left out). "Agent (after: …)" is a message the agent wrote by
    itself when a helper it started (a sub-agent, a background build) finished: it often reports
    that the work is built, installed, fixed or answered.

    Return ONLY a JSON object, no prose:
    {"goal": "...", "open": [{"who": "you", "text": "..."}, {"who": "agent", "text": "..."}],
     "now": "...", "check": {"text": "...", "url": "..."},
     "update": [{"id": "t2", "state": "done", "status": "...", "last": 57, "links": ["https://..."]}],
     "new": [{"title": "...", "state": "working", "status": "...", "first": 50, "last": 57, "links": []}],
     "moves": [{"m": "m1", "topic": "t3"}],
     "drift": false}

    "goal": what this session works on now, max 12 words, plain words. Say the thing itself
      ("Show doc and dev links in the Switchboard panel"), not "Calvin wants…".
    "open": what was raised in this session and is not finished, most important first, max 5,
      each max 14 words.
      who "you": it waits for Calvin: a question the agent asked him, a choice, something to look
        at or try, a step only he can do.
      who "agent": work Calvin asked for or the agent promised that is not done, was put off for
        later, or was dropped without a word.
      Leave out what is done, what Calvin rejected or said to skip, work handed to another
      session, and routine steps agents do by themselves (tests, CI, screenshots) unless they are
      stuck. [] when nothing is open.
    "now": where the session stands right now, one sentence, max 16 words.
    "check": the one thing Calvin should look at next, max 14 words, that makes sense without
      the log, with the link to look at it (a URL from the log: a Doc, a PR, a dev page); null
      when nothing waits for him or there is no link for it.
    "update": topics of the current list that the log has news about: a new state, a new status,
      a later message about it. Only what changed; leave out topics without news. You cannot
      remove or rename a topic: one that ended is "done", one put off is "later". For a topic
      marked "Calvin set", never give a state (he decided it); its status and "last" may change.
      "last": the number of the latest message about it.
    "new": pieces of work in the log that no current topic covers, in the order they came up.
      A topic is a piece of work at the level Calvin plans at: "Replace Selectize", "API for
      custom objects", "Stripe import and Quickpay questions". A question Calvin asked that took
      real work (research, an answer with findings) is a topic too. Never a step, a check, a
      test, a question or a to-do inside a piece of work, and never a second topic for what a
      current topic covers (add to that one instead).
      "title" max 6 words, the piece of work itself; "first": the number of the message where it
      came up; "last": the latest message about it.
    For "update" and "new":
      "state": "working" (the agent is on it), "you" (it waits for Calvin), "done" (finished,
        answered, or shipped) or "later" (put off);
      a later message in the log that reports the work built, installed, shipped, fixed or
        answered ends "working": the topic is then "done" (or "you" when that report asks Calvin
        for a decision or to look at or try something), even when its state under "Topics now"
        says "working". Before you leave a topic "working", look for such a report after its
        last message. A topic that is "you" stays "you" until the log shows Calvin looked,
        decided or dropped it: never make it "done" only because later work came;
      "status": where it stands, one sentence, max 22 words, that makes sense to Calvin without
        the log. If it waits for him, say the decision or the thing to look at itself and where it
        is, never "answer Q5 to Q7". For work handed to another session, say which session.
      "links": at most 2 URLs from the log for this piece of work (its Simplero Doc first, then
        its PR), [] when none.
      "to": only when the log says another session took over this topic's own work (Calvin: "I'll
        have the push-notif session do it", or the agent handed it off): that session's name,
        exactly as under "Other sessions"; else leave it out. A session that took over another
        topic of the same turn is not this topic's.
    "moves": for each item under "Sent to other sessions", the topic whose work it hands over or
      tells about: a current id, or "new:0" for the first item of your "new", "new:1" for the
      second, and so on. Every item gets one. Read what was sent: it is the topic that text asks
      the other session to do, not another topic of the same turn. Two items to the same
      session about the same work go to the same topic.
    "drift": true when the latest messages work on something none of the earlier topics covers,
      so it may need its own Doc or session; else false.
    Write each item like a task title: short and plain, no "I", "me", "my" or "your", no markdown.
    If the log ends with a new message from Calvin, the agent has not answered it yet: it is open
    work for the agent, not for him.

    """

    /// The log for the model: as many of the latest messages as fit in `budget`, and always the
    /// ones since `since` (up to three times the budget). When it does not start at the
    /// beginning: the compaction summary and the first message first.
    static func log(_ s: Scan, since: Int, budget: Int) -> String {
        func cut(_ t: String, _ n: Int) -> String {
            guard t.count > n else { return t }
            return String(t.prefix(n * 2 / 5)) + " […] " + String(t.suffix(n * 3 / 5))
        }
        let lines = s.msgs.map { m in
            let who = m.you ? "Calvin" : m.after.map { "Agent (after: \($0))" } ?? "Agent"
            return "[#\(m.n)] \(who): " + cut(m.text, m.you ? 3000 : 4000)
        }
        var tail: [String] = []
        var used = 0
        for (i, l) in lines.enumerated().reversed() {
            let newer = s.msgs[i].n > since
            if used + l.count > (newer ? budget * 3 : budget) { break }
            tail.insert(l, at: 0)
            used += l.count + 2
        }
        var head: [String] = []
        if tail.count < lines.count {
            if let sum = s.summary { head.append("Summary of an earlier part (written when the log was compacted):\n" + cut(sum, 6000)) }
            if let first = lines.first, !tail.contains(first) {
                head.append("First message:\n" + first)
                head.append("[…]")
            }
        }
        return (head + tail).joined(separator: "\n\n")
    }

    /// The model's input: the prompt, the topics now, the moves it has not placed yet, the log.
    static func input(_ topics: [SBTopic], fixed: [String: String], moves: [SBMove], names: [String], s: Scan, since: Int, budget: Int) -> String {
        func num(_ r: SBMsgRef?) -> String {
            guard let r, let m = s.msgs.first(where: { $0.ref.u == r.u }) else { return "?" }
            return "#\(m.n)"
        }
        var out = prompt
        out += "\nTopics now:\n"
        if topics.isEmpty { out += "(none yet)\n" }
        let placed = Dictionary(grouping: moves.filter { $0.topic != nil }, by: { $0.topic! })
        for t in topics {
            var l = "\(t.id) · \(t.title) · \(t.state)"
            if let f = fixed[t.id] { l += " (Calvin set: \(f))" }
            l += " · first \(num(t.first)) · last \(num(t.last))"
            let sent = Set((placed[t.id] ?? []).map(\.name) + (t.to ?? []))
            if !sent.isEmpty { l += " · sent to " + sent.sorted().joined(separator: ", ") }
            if let st = t.status { l += " · " + st }
            out += l + "\n"
        }
        let open = moves.enumerated().filter { $0.element.topic == nil }
        if !open.isEmpty {
            out += "\nSent to other sessions:\n"
            for (i, m) in open {
                let at = s.msgs.last(where: { $0.ref.at <= m.ref.at + 0.001 && $0.you })?.n
                out += "m\(i + 1) · at #\(at.map(String.init) ?? "?") · switchboard \(m.kind) \(m.name): \"\(m.text.prefix(240))\"\n"
            }
        }
        let log = log(s, since: since, budget: budget)
        let named = mentioned(names, in: log)
        if !named.isEmpty { out += "\nOther sessions:\n" + named.joined(separator: ", ") + "\n" }
        out += "\nLog:\n\n" + log
        return out
    }

    /// The session names that the text mentions (as a word).
    static func mentioned(_ names: [String], in text: String) -> [String] {
        let low = text.lowercased()
        return Array(Set(names.filter { n in
            guard n.count >= 3 else { return false }
            let l = n.lowercased()
            var from = low.startIndex
            while let r = low.range(of: l, range: from..<low.endIndex) {
                let before = r.lowerBound == low.startIndex ? " " : low[low.index(before: r.lowerBound)]
                let after = r.upperBound == low.endIndex ? " " : low[r.upperBound]
                func word(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "-" || c == "_" }
                if !word(before) && !word(after) { return true }
                from = r.upperBound
            }
            return false
        })).sorted()
    }

    // MARK: Putting the answer in

    static let states: Set<String> = ["working", "you", "done", "later"]

    /// The topics of a brief made with an older prompt (v2): its topics and "later" items, with ids.
    static func migrate(_ b: SBBrief?) -> [SBTopic] {
        guard let b else { return [] }
        var out: [SBTopic] = []
        for t in b.topics ?? [] {
            out.append(SBTopic(id: "t\(out.count + 1)", title: t.title, state: states.contains(t.state) ? t.state : "working",
                               status: t.status, links: t.links, first: nil, last: nil, at: b.at))
        }
        for l in b.later ?? [] where !out.contains(where: { same($0.title, l) }) {
            out.append(SBTopic(id: "t\(out.count + 1)", title: l, state: "later", status: nil, links: [], first: nil, last: nil, at: b.at))
        }
        return out
    }

    static func same(_ a: String, _ b: String) -> Bool {
        func n(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        return n(a) == n(b)
    }

    /// The model's answer, put into the topics it already had. Topics are only added, never
    /// taken away or renamed; Calvin's own states are not changed (the panel shows his anyway).
    static func apply(_ j: [String: Any], topics old: [SBTopic], seq: Int, fixed: [String: String],
                      moves found: [SBMove], prevMoves: [SBMove], names: [String], s: Scan, now: Double) -> (topics: [SBTopic], moves: [SBMove], seq: Int) {
        var topics = old
        var seq = seq
        func ref(_ x: Any?) -> SBMsgRef? {
            guard let n = (x as? NSNumber)?.intValue ?? (x as? String).flatMap({ Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "#"))) }),
                  n >= 1, n <= s.msgs.count else { return nil }
            let m = s.msgs[n - 1]
            return m.turn ?? m.ref
        }
        func links(_ x: Any?) -> [String] {
            ((x as? [Any]) ?? []).compactMap { $0 as? String }.filter { $0.hasPrefix("http") }
        }
        func text(_ x: Any?) -> String? {
            (x as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        func later(_ a: SBMsgRef?, _ b: SBMsgRef?) -> SBMsgRef? {
            guard let a else { return b }
            guard let b else { return a }
            return b.at >= a.at ? b : a
        }
        func update(_ i: Int, _ d: [String: Any]) {
            if let st = d["state"] as? String, states.contains(st), fixed[topics[i].id] == nil { topics[i].state = st }
            if let st = text(d["status"]) { topics[i].status = st }
            if topics[i].first == nil, let f = ref(d["first"]) { topics[i].first = f }
            if let l = ref(d["last"]) { topics[i].last = later(topics[i].last, l) }
            if topics[i].first == nil { topics[i].first = topics[i].last }
            for u in links(d["links"]) where !topics[i].links.contains(u) { topics[i].links.append(u) }
            // A session the model names must be one Switchboard knows (or one this session sent work to).
            if let to = text(d["to"]), let n = (names + found.map(\.name)).first(where: { $0.lowercased() == to.lowercased() }) {
                var all = topics[i].to ?? []
                if !all.contains(n) { all.append(n) }
                topics[i].to = all
            }
            if topics[i].links.count > 3 { topics[i].links = Array(topics[i].links.suffix(3)) }
        }
        for x in (j["update"] as? [Any]) ?? [] {
            guard let d = x as? [String: Any], let id = d["id"] as? String, let i = topics.firstIndex(where: { $0.id == id }) else { continue }
            update(i, d)
        }
        // New topics; the index of each item of "new" → its topic id (for "new:N" in moves).
        var newIDs: [Int: String] = [:]
        for (n, x) in ((j["new"] as? [Any]) ?? []).enumerated() {
            guard let d = x as? [String: Any], let title = text(d["title"]) else { continue }
            if let i = topics.firstIndex(where: { same($0.title, title) }) {
                update(i, d)
                newIDs[n] = topics[i].id
                continue
            }
            seq += 1
            let st = d["state"] as? String ?? "working"
            let f = ref(d["first"]), l = ref(d["last"])
            var t = SBTopic(id: "t\(seq)", title: String(title.prefix(80)), state: states.contains(st) ? st : "working",
                            status: text(d["status"]), links: Array(links(d["links"]).prefix(2)),
                            first: f ?? l, last: later(f, l), at: now)
            if t.last == nil { t.last = t.first }
            topics.append(t)
            newIDs[n] = t.id
            update(topics.count - 1, ["to": d["to"] ?? NSNull()])
        }
        // Moves: found in the transcript every time; the topic each hands over stays as placed.
        var moves = found
        for i in moves.indices { moves[i].topic = prevMoves.first(where: { $0.id == moves[i].id })?.topic }
        let unplaced = moves.indices.filter { moves[$0].topic == nil }
        var answer: [String: String] = [:]
        for x in (j["moves"] as? [Any]) ?? [] {
            guard let d = x as? [String: Any], let m = d["m"] as? String, let t = d["topic"] as? String else { continue }
            answer[m] = t
        }
        for (k, i) in unplaced.enumerated() {
            if let t = answer["m\(k + 1)"] {
                if t.hasPrefix("new:"), let n = Int(t.dropFirst(4)), let id = newIDs[n] { moves[i].topic = id }
                else if topics.contains(where: { $0.id == t }) { moves[i].topic = t }
            }
            // Not placed by the model: the topic that names that session, else a topic of its own.
            if moves[i].topic == nil {
                let name = moves[i].name.lowercased()
                if let t = topics.last(where: { "\($0.title) \($0.status ?? "")".lowercased().contains(name) }) {
                    moves[i].topic = t.id
                } else {
                    seq += 1
                    let words = moves[i].text.split(separator: " ").prefix(8).joined(separator: " ")
                    topics.append(SBTopic(id: "t\(seq)", title: "Sent to \(moves[i].name)", state: "working",
                                          status: words.isEmpty ? nil : words + "…", links: [],
                                          first: moves[i].ref, last: moves[i].ref, at: now))
                    moves[i].topic = "t\(seq)"
                }
            }
            if let id = moves[i].topic, let ti = topics.firstIndex(where: { $0.id == id }) {
                topics[ti].last = later(topics[ti].last, moves[i].ref)
                if topics[ti].first == nil { topics[ti].first = moves[i].ref }
            }
        }
        return (topics, moves, seq)
    }

    // MARK: One turn, for the panel

    /// The turn that starts at `ref`: Calvin's ask and the agent's answer, in short form. A turn
    /// often covers several topics: with `focus` (the topic's name and status), the short form
    /// is the part of each that is about it. When `ref` is an agent message (one with no ask of
    /// Calvin's before it in the file, as after a compaction), that message is the turn: no ask,
    /// its text the answer, never the next turn.
    static func turn(_ path: String, _ ref: SBMsgRef, title: String = "", status: String = "") -> [String: Any]? {
        var start: Int?
        // The line where it was; else look for its uuid (a file written again).
        let needle = Data("\"uuid\":\"\(ref.u)\"".utf8)
        lines(path, from: ref.off, max: 1) { line, _ in
            if line.range(of: needle) != nil { start = ref.off }
            return false
        }
        if start == nil {
            lines(path) { line, off in
                if line.range(of: needle) != nil { start = off; return false }
                return true
            }
        }
        guard let start else { return nil }
        var ask: String?
        var at = ref.at
        var answers: [String] = []
        var tools = 0
        var began = false
        lines(path, from: start, max: 32 << 20) { line, _ in
            guard line.starts(with: Data(#"{"parentUuid""#.utf8)) || line.starts(with: Data(#"{"type":"user""#.utf8))
                    || line.starts(with: Data(#"{"type":"assistant""#.utf8)),
                  let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  j["isSidechain"] as? Bool != true, let type = j["type"] as? String else { return true }
            if !began {
                began = true
                // An agent message, or Calvin's message typed during a turn: the turn starts here.
                if type == "assistant" { ask = "" }
                else if type == "attachment" { ask = queuedText(j) ?? ""; return true }
            }
            if type == "user" {
                if j["isCompactSummary"] as? Bool == true { return true }
                guard let t = youText(j) else { return true }
                if ask == nil {
                    ask = t
                    at = (j["timestamp"] as? String).flatMap { iso.date(from: $0)?.timeIntervalSince1970 } ?? at
                    return true
                }
                return false   // the next turn
            }
            guard ask != nil, type == "assistant" else { return true }
            for b in ((j["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? [] {
                if b["type"] as? String == "tool_use" { tools += 1 }
                if b["type"] as? String == "text", let t = b["text"] as? String {
                    let x = t.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !x.isEmpty, x != "(no content)" { answers.append(x) }
                }
            }
            return true
        }
        guard let ask, !(ask.isEmpty && answers.isEmpty) else { return nil }
        func short(_ t: String, _ n: Int) -> String {
            guard t.count > n else { return t }
            let cut = t.prefix(n)
            let end = cut.lastIndex(where: { ".!?\n".contains($0) }).map { cut[...$0] } ?? cut
            return String(end.count > n / 2 ? end : cut).trimmingCharacters(in: .whitespacesAndNewlines) + " …"
        }
        // The words of its name count three times as much as those of its status.
        var words: [String: Int] = [:]
        for w in keywords(status) { words[w] = 1 }
        for w in keywords(title) { words[w] = 3 }
        // The answer: of the turn's messages that say something (the ones before are often "Let me
        // look"), the one most about the topic, the later one when two are as much; with no word
        // of the topic in any, the last. A turn runs on through the reports of helpers it started,
        // which are often about other work.
        func score(_ t: String) -> Int {
            Set(t.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { String($0.prefix(5)) })
                .reduce(0) { $0 + (words[$1] ?? 0) }
        }
        let long = answers.filter { $0.count >= 120 }
        let scored = long.enumerated().map { (i: $0.offset, s: score($0.element)) }
        let top = scored.max { ($0.s, $0.i) < ($1.s, $1.i) }
        let answer = top.flatMap { $0.s >= 3 ? long[$0.i] : nil } ?? long.last ?? answers.last
        return ["ask": short(about(ask, words, 700), 700), "answer": answer.map { short(about($0, words, 1400), 1400) } ?? "",
                "at": Int(at), "tools": tools, "u": ref.u]
    }

    /// Words of a topic's name and status that say what it is about (no small words), as stems.
    static func keywords(_ s: String) -> Set<String> {
        let skip: Set<String> = ["the", "and", "for", "with", "from", "that", "this", "into", "when", "what", "will", "about", "still",
                                 "done", "built", "session", "handed", "being", "waits", "their", "there", "which", "other", "needs"]
        return Set(s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            .filter { $0.count >= 3 && !skip.contains($0) }.map { String($0.prefix(5)) })
    }

    /// The part of a long text that is about the topic: its blocks (paragraphs, list items under
    /// their heading) scored by the topic's words; the best one and what follows it, up to `n`.
    /// The text itself when it is short or no block is about the topic.
    static func about(_ text: String, _ words: [String: Int], _ n: Int) -> String {
        guard text.count > n, !words.isEmpty else { return text }
        let blocks = text.components(separatedBy: "\n\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard blocks.count > 1 else { return text }
        func score(_ b: String) -> Int {
            let w = Set(b.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { String($0.prefix(5)) })
            return w.reduce(0) { $0 + (words[$1] ?? 0) }
        }
        let scores = blocks.map(score)
        guard let best = scores.indices.max(by: { scores[$0] < scores[$1] }), scores[best] >= 3 else { return text }
        // A block that is only a heading goes with the block after it; a block after a heading starts with it.
        var start = best
        if start > 0, blocks[start - 1].hasPrefix("#") || (blocks[start - 1].hasPrefix("**") && blocks[start - 1].count < 80) { start -= 1 }
        var out = ""
        for b in blocks[start...] {
            if !out.isEmpty && out.count + b.count > n { break }
            out += (out.isEmpty ? "" : "\n\n") + b
        }
        return (start > 0 ? "… " : "") + out
    }
}
