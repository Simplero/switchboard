import CryptoKit
import Foundation

/// Reading a coding agent's terminal: is it working, asking for permission, or idle;
/// what it is doing; the part of the screen that is the conversation.
enum SBScreen {
    // The patterns are in switchboard-rules.json (SBRules): the Switchboard node on another
    // machine reads the same file.
    static let spinner = SBRules.screen("spinner")
    static let codexWorking = SBRules.screen("codexWorking")
    /// Antigravity CLI (agy) while it works: "esc to cancel" under the prompt box, and a
    /// braille spinner in front of what it thinks. Newer versions put the mode and model on the
    /// same line ("esc to cancel   auto · Gemini 4 Neon · high").
    static let agyWorking = SBRules.screen("agyWorking")
    /// Pi while it works: a braille spinner and what it does inside the rule over its prompt
    /// ("── ⠴ Working ─────").
    static let piWorking = SBRules.screen("piWorking")
    static let brailleSpinner = SBRules.screen("brailleSpinner")
    static let permission = SBRules.screen("permission")
    static let noise = SBRules.screen("noise")
    static let rule = SBRules.screen("rule")
    static let footer = SBRules.screen("footer")
    static let shellTitle = SBRules.screen("shellTitle")
    static let titleLead = SBRules.screen("titleLead")

    static func matches(_ r: NSRegularExpression, _ s: String) -> Bool {
        r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Lines like Python's str.splitlines(): no empty last line for a trailing newline.
    static func lines(_ s: String) -> [String] {
        // The same line ends as Python: \n \r \r\n \v \f \x1c \x1d \x1e \x85 \u2028 \u2029.
        var out: [String] = []
        var cur = String.UnicodeScalarView()
        var it = s.unicodeScalars.makeIterator()
        var pending: Unicode.Scalar? = nil
        while let c = pending ?? it.next() {
            pending = nil
            switch c.value {
            case 0x0D:
                out.append(String(cur)); cur = .init()
                if let n = it.next(), n.value != 0x0A { pending = n }
            case 0x0A, 0x0B, 0x0C, 0x1C, 0x1D, 0x1E, 0x85, 0x2028, 0x2029:
                out.append(String(cur)); cur = .init()
            default:
                cur.append(c)
            }
        }
        if !cur.isEmpty { out.append(String(cur)) }
        return out
    }

    static func strip(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    static func rstrip(_ s: String) -> String {
        var end = s.endIndex
        while end > s.startIndex {
            let before = s.index(before: end)
            guard s[before].isWhitespace else { break }
            end = before
        }
        return String(s[..<end])
    }

    /// The screen without Claude's input box and status lines below it, so typing,
    /// clicking or a blinking cursor does not count as a new agent message.
    static func conversationPart(_ screen: String) -> String {
        var ls = lines(screen)
        let rules = ls.indices.filter { matches(rule, ls[$0]) }
        let tailRules = rules.filter { $0 >= ls.count - 25 }
        if tailRules.count >= 2 {
            ls = Array(ls[..<tailRules[tailRules.count - 2]])
        } else if let last = tailRules.last {
            ls = Array(ls[..<last])
        }
        return ls.filter { !strip($0).isEmpty && !matches(footer, $0) }.map(rstrip).joined(separator: "\n")
    }

    /// The last lines of the screen without the agent's chrome, for the summary.
    static func cleanTail(_ screen: String, _ n: Int = 70) -> String {
        let ls = lines(screen).map(rstrip).filter { !matches(noise, $0) }
        return strip(ls.suffix(n).joined(separator: "\n"))
    }

    /// Work that goes on after Claude's turn: its footer counts background shells, monitors
    /// and agents ("· 2 shells", "· 1 monitor"), and a running agent's row starts with ◯.
    static let backgroundWork = SBRules.screen("backgroundWork")

    static func backgroundBusy(_ screen: String) -> Bool {
        lines(screen).filter { !strip($0).isEmpty }.suffix(5).contains { matches(backgroundWork, $0) }
    }

    /// What is in Claude's prompt box: "" when it is empty, else its text (what you typed, or
    /// Claude's grey suggestion of your next message). Nil when no prompt box shows (a menu
    /// or a dialog is open).
    static func promptText(_ screen: String) -> String? {
        let ls = lines(screen)
        guard let i = ls.lastIndex(where: { $0.hasPrefix("❯") }), i > 0, matches(rule, ls[i - 1]) else { return nil }
        var parts = [String(ls[i].dropFirst())]
        var j = i + 1
        while j < ls.count, !matches(rule, ls[j]) { parts.append(ls[j]); j += 1 }
        guard j < ls.count else { return nil }   // no line under it: not the prompt box
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// The last n lines of the screen that are not empty.
    static func lastLines(_ screen: String, _ n: Int = 15) -> [String] {
        Array(lines(screen).filter { !strip($0).isEmpty }.suffix(n))
    }

    /// Claude stopped at its plan limit ("You've hit your limit", "usage limit reached") in the
    /// last lines of the screen.
    static func hitLimit(_ screen: String) -> Bool {
        let last = lastLines(screen).joined(separator: "\n").lowercased()
        return last.contains("hit your limit") || last.contains("usage limit reached") || last.contains("limit reached ∙") || last.contains("limit reached ·")
    }

    /// Claude's sign-in error: "Please run /login · API Error: 401 OAuth access token has expired",
    /// "Not logged in · Please run /login". The words must start a line (after Claude's ⎿ or ⏺),
    /// or, for the status line, come after "·" or a wide gap. A conversation that only talks
    /// about the error does not count.
    static let loginError = SBRules.screen("loginError")

    /// Claude's sign-in stopped working: its error is in the last lines of the screen.
    static func loginFailed(_ screen: String) -> Bool {
        lastLines(screen).contains { matches(loginError, $0) }
    }

    /// The prompt line of Codex (›), Grok (│ ❯) or Antigravity (│ >): the agent waits for input.
    static let agentPromptLine = SBRules.screen("agentPromptLine")

    /// Codex, Grok or Antigravity shows its prompt and does not work: it reads what you type now.
    /// `ignore`: the command typed into the shell (a shell prompt can look like an agent's prompt).
    static func agentPrompt(_ screen: String, ignore: String? = nil) -> Bool {
        let cmd = ignore.map { String(strip($0).prefix(24)) } ?? ""
        let last = lines(screen).map(strip).filter { !$0.isEmpty }.suffix(8)
        let prompt = last.contains { matches(agentPromptLine, $0) && (cmd.isEmpty || !$0.contains(cmd)) }
        return prompt && state(screen) == "idle"
    }

    /// What is in the prompt of Codex, Grok or Antigravity (its last prompt line): "" when it is
    /// empty, else its first line (what you typed, or a grey hint). Nil when no prompt shows.
    static func agentPromptBox(_ screen: String) -> String? {
        guard let line = lines(screen).last(where: { matches(agentPromptLine, $0) }) else { return nil }
        var s = strip(line)
        if s.hasPrefix("│") { s = strip(String(s.dropFirst())) }
        guard let mark = s.first, "›❯>".contains(mark) else { return nil }
        return strip(String(s.dropFirst()))
    }

    /// "permission", "working" or "idle".
    static func state(_ screen: String) -> String {
        let last = Array(lines(screen).filter { !strip($0).isEmpty }.suffix(25))
        if matches(permission, last.joined(separator: "\n")) { return "permission" }
        for l in last.suffix(12) where matches(spinner, l) || matches(codexWorking, l) || matches(agyWorking, l) || matches(piWorking, l) { return "working" }
        return "idle"
    }

    /// The agent's own "working" line (spinner and what it does).
    static func workingLine(_ screen: String) -> String {
        for l in lines(screen).filter({ !strip($0).isEmpty }).reversed() where matches(spinner, l) || matches(codexWorking, l) || matches(brailleSpinner, l) || matches(piWorking, l) {
            return matches(piWorking, l) ? piLine(l) : strip(l)
        }
        return ""
    }

    /// Pi's working line is inside a rule, after a spinner: what it does without them, and nothing
    /// for its plain "Working" (the row already says Working).
    static func piLine(_ l: String) -> String {
        var t = strip(l.trimmingCharacters(in: CharacterSet(charactersIn: "─ ")))
        if let c = t.unicodeScalars.first, (0x2801...0x28FF).contains(c.value) { t = strip(String(t.unicodeScalars.dropFirst())) }
        return t == "Working" ? "" : t
    }

    /// Claude's terminal title without its status mark (✳, spinner); nil for a shell
    /// prompt or a placeholder.
    static func cleanTerminalTitle(_ t: String?) -> String? {
        let s0 = strip(t ?? "")
        let s = strip(titleLead.stringByReplacingMatches(in: s0, range: NSRange(s0.startIndex..., in: s0), withTemplate: ""))
        if s.isEmpty || matches(shellTitle, s) { return nil }
        return String(s.prefix(60))
    }

    /// The summary cache key of a screen: its last 40 conversation lines.
    static func summaryKey(_ screen: String) -> String {
        let convo = conversationPart(screen)
        let text = lines(convo).suffix(40).joined(separator: "\n")
        return Insecure.SHA1.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Claude's question when it resumes a conversation that another account started (a login
/// switch): "This session belongs to another account … ❯ Exit Claude Code / Change login /
/// Copy to c@corre.li and continue", then "Copy this session to c@corre.li? … Continue / ❯ Go Back".
/// Switchboard moved the session on purpose, so it answers both: Copy to … and continue, then
/// Continue. It never picks Exit, Change login or Go Back.
enum SBOwnerDialog {
    enum Step: Equatable {
        /// Move the cursor this many options (down when positive).
        case move(Int)
        case enter
    }

    /// The next key for the dialog on this screen, or nil when the screen shows none of them.
    static func step(_ screen: String) -> Step? {
        let lines = screen.components(separatedBy: "\n")
        guard let foot = lines.lastIndex(where: { $0.contains("enter to confirm") }) else { return nil }
        guard let head = lines[..<foot].lastIndex(where: {
            $0.contains("This session belongs to another account") || $0.contains("Copy this session to ")
        }) else { return nil }
        guard foot - head < 25 else { return nil }
        var options: [(text: String, cursor: Bool)] = []
        for l in lines[(head + 1)..<foot] {
            var t = l.trimmingCharacters(in: .whitespaces)
            let cursor = t.hasPrefix("❯")
            if cursor { t = String(t.dropFirst()).trimmingCharacters(in: .whitespaces) }
            guard isOption(t) else { continue }
            options.append((t, cursor))
        }
        guard let at = options.firstIndex(where: \.cursor) else { return nil }
        guard let want = options.firstIndex(where: { $0.text.hasPrefix("Copy to ") && $0.text.hasSuffix(" and continue") })
                ?? options.firstIndex(where: { $0.text == "Continue" }) else { return nil }
        return at == want ? .enter : .move(want - at)
    }

    private static func isOption(_ t: String) -> Bool {
        ["Exit Claude Code", "Change login", "Continue", "Go Back"].contains(t)
            || (t.hasPrefix("Copy to ") && t.hasSuffix(" and continue"))
    }
}
