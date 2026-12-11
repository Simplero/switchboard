import Foundation

/// A conversation as the phone shows it: what you asked, what the agent answered, and the
/// tools it ran, read from the file the agent writes:
/// - Claude: ~/.claude*/projects/<folder>/<session id>.jsonl
/// - Codex: ~/.codex/sessions/YYYY/MM/DD/rollout-<time>-<id>.jsonl
/// - Grok: ~/.grok/sessions/<folder>/<id>/chat_history.jsonl
/// - Antigravity (agy): ~/.gemini/antigravity-cli/brain/<id>/.system_generated/logs/transcript_full.jsonl
///   (transcript.jsonl cuts long steps; older versions write only that one)
///
/// A Reader reads the end of the file once, then only what the agent appends. For a session
/// on another machine it reads that machine's file over ssh. Thinking, sub-agents, hook
/// output and request logs are left out. A tool's result arrives later than its call: the
/// call's item changes then (same id), and the phone replaces it. These files are only read.
enum SBConversation {
    struct Item {
        var id: String
        /// "you", "ai", "tool" or "note".
        var role: String
        var text: String = ""
        var at: Double = 0
        var tool: String?
        /// What the tool works on: the command, the file, the search.
        var detail: String?
        var output: String?
        var failed = false
        var done = false

        var json: [String: Any] {
            var o: [String: Any] = ["id": id, "r": role, "x": text, "at": Int(at)]
            if let tool { o["tn"] = tool }
            if let detail { o["td"] = detail }
            if let output { o["to"] = output }
            if role == "tool" {
                o["te"] = failed
                o["tok"] = done
            }
            return o
        }
    }

    final class Reader: @unchecked Sendable {
        let path: String
        /// "claude", "codex", "grok" or "agy": the format of the file.
        let kind: String
        /// The machine the file is on (read over ssh); nil: on this Mac.
        let machine: SBMachines.Machine?
        private var offset: UInt64 = 0
        private var partial = Data()
        private(set) var items: [Item] = []
        private var index: [String: Int] = [:]
        /// Codex: the file has item_completed events, so its older message events repeat them.
        private var codexItems = false
        /// Antigravity: the tool calls whose results did not come yet, in order.
        private var agyPending: [String] = []

        /// How much of the file's end the first read takes. Transcripts hold large request
        /// logs, so a few MB still covers the recent conversation.
        static let firstRead: UInt64 = 6_000_000
        /// The same over ssh, from another machine.
        static let firstReadRemote: UInt64 = 3_000_000
        static let keep = 400
        /// A hand-off to another agent (Continue in) reads much more and keeps more items.
        static let longRead: UInt64 = 40_000_000
        static let longReadRemote: UInt64 = 12_000_000
        static let longKeep = 5000
        /// How much of the file's end the first read takes, here and over ssh, and how many items stay.
        private let window: UInt64
        private let remoteWindow: UInt64
        private let keepItems: Int

        /// `long`: read much more of the file (a hand-off), not only the recent part the phone shows.
        init(path: String, kind: String = "claude", machine: SBMachines.Machine? = nil, long: Bool = false) {
            self.path = path
            self.kind = kind
            self.machine = machine
            window = long ? Self.longRead : Self.firstRead
            remoteWindow = long ? Self.longReadRemote : Self.firstReadRemote
            keepItems = long ? Self.longKeep : Self.keep
        }

        /// The first read: the last items of the conversation.
        func start() -> [Item] {
            if let machine { return startRemote(machine) }
            let size = Self.size(path)
            offset = size > window ? size - window : 0
            let skipFirst = offset > 0      // the first line is cut in the middle
            _ = readNew(skippingFirstLine: skipFirst)
            return items
        }

        /// What changed since the last read: new items, and tool calls whose result came.
        func poll() -> [Item]? {
            if let machine { return pollRemote(machine) }
            let size = Self.size(path)
            if size < offset {
                // A new file under the same name (rare): start again.
                items = []
                index = [:]
                partial = Data()
                codexItems = false
                agyPending = []
                return start()
            }
            guard size > offset else { return [] }
            return readNew(skippingFirstLine: false)
        }

        static func size(_ path: String) -> UInt64 {
            ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.uint64Value ?? 0
        }

        // MARK: A file on another machine

        /// The first read over ssh worked (until then each poll tries it again).
        private var remoteStarted = false

        private func startRemote(_ m: SBMachines.Machine) -> [Item] {
            guard let r = SBConversation.remoteRead(m, path, from: nil, max: remoteWindow) else { return [] }
            remoteStarted = true
            offset = r.from
            partial = Data()
            _ = take(r.data, skippingFirstLine: r.from > 0)    // the first line is cut in the middle
            return items
        }

        private func pollRemote(_ m: SBMachines.Machine) -> [Item]? {
            guard remoteStarted else { return startRemote(m) }
            guard let r = SBConversation.remoteRead(m, path, from: offset, max: remoteWindow) else { return [] }
            if r.from != offset {
                // A new file under the same name (rare): start again.
                items = []
                index = [:]
                partial = Data()
                codexItems = false
                agyPending = []
                offset = r.from
                _ = take(r.data, skippingFirstLine: r.from > 0)
                return items
            }
            guard !r.data.isEmpty else { return [] }
            return take(r.data, skippingFirstLine: false)
        }

        private func readNew(skippingFirstLine: Bool) -> [Item] {
            guard let fh = FileHandle(forReadingAtPath: path) else { return [] }
            defer { try? fh.close() }
            try? fh.seek(toOffset: offset)
            let data = fh.readDataToEndOfFile()
            return take(data, skippingFirstLine: skippingFirstLine)
        }

        /// The bytes that follow `offset`: the items they add or change.
        private func take(_ data: Data, skippingFirstLine: Bool) -> [Item] {
            // Where the buffer starts in the file: a line's place in the file is its id
            // for Grok, whose lines have none.
            let base = offset - UInt64(partial.count)
            offset += UInt64(data.count)
            var buf = partial
            buf.append(data)
            if kind == "codex", !codexItems, buf.range(of: Data(#""item_completed""#.utf8)) != nil { codexItems = true }
            var changed: [String] = []
            var start = buf.startIndex
            var first = skippingFirstLine
            while let nl = buf[start...].firstIndex(of: 0x0A) {
                let line = buf[start..<nl]
                let at = base + UInt64(start - buf.startIndex)
                start = buf.index(after: nl)
                if first { first = false; continue }
                switch kind {
                case "codex": changed.append(contentsOf: parseCodex(line, at: at))
                case "grok": changed.append(contentsOf: parseGrok(line, at: at))
                case "agy": changed.append(contentsOf: parseAgy(line))
                default: changed.append(contentsOf: parse(line))
                }
            }
            partial = Data(buf[start...])
            trim()
            var seen = Set<String>()
            return changed.reversed().filter { seen.insert($0).inserted }.reversed().compactMap { id in index[id].map { items[$0] } }
        }

        private func trim() {
            guard items.count > keepItems + 100 else { return }
            items.removeFirst(items.count - keepItems)
            index = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id, $0) })
        }

        private func put(_ item: Item) {
            if let i = index[item.id] { items[i] = item } else { index[item.id] = items.count; items.append(item) }
        }

        /// One line of Claude's transcript: the ids of the items it added or changed.
        private func parse(_ line: Data) -> [String] {
            // Request logs and bookkeeping lines start with their type; the conversation's
            // lines start with "parentUuid". Skip the rest without decoding them.
            guard line.starts(with: Data(#"{"parentUuid""#.utf8)) || line.starts(with: Data(#"{"type":"user""#.utf8))
                    || line.starts(with: Data(#"{"type":"assistant""#.utf8)),
                  let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return [] }
            if j["isSidechain"] as? Bool == true { return [] }
            let type = j["type"] as? String ?? ""
            let uuid = j["uuid"] as? String ?? UUID().uuidString
            let at = (j["timestamp"] as? String).flatMap(Self.date) ?? 0
            let content = (j["message"] as? [String: Any])?["content"]
            switch type {
            case "user":
                return user(j, uuid: uuid, at: at, content: content)
            case "assistant":
                guard let blocks = content as? [[String: Any]] else { return [] }
                var out: [String] = []
                for (n, b) in blocks.enumerated() {
                    switch b["type"] as? String {
                    case "text":
                        let text = (b["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty, text != "(no content)" else { continue }
                        let id = "\(uuid)#\(n)"
                        put(Item(id: id, role: "ai", text: text, at: at))
                        out.append(id)
                    case "tool_use":
                        guard let id = b["id"] as? String else { continue }
                        let name = b["name"] as? String ?? "Tool"
                        let input = b["input"] as? [String: Any] ?? [:]
                        var item = index[id].map { items[$0] } ?? Item(id: id, role: "tool", at: at)
                        item.tool = Self.toolName(name)
                        item.detail = Self.detail(name, input)
                        put(item)
                        out.append(id)
                    default:
                        continue
                    }
                }
                return out
            case "system":
                if j["subtype"] as? String == "compact_boundary" {
                    put(Item(id: uuid, role: "note", text: "Conversation compacted", at: at))
                    return [uuid]
                }
                return []
            default:
                return []
            }
        }

        private func user(_ j: [String: Any], uuid: String, at: Double, content: Any?) -> [String] {
            // The summary a compaction leaves for Claude is not something you said.
            if j["isCompactSummary"] as? Bool == true || j["isVisibleInTranscriptOnly"] as? Bool == true { return [] }
            if let text = content as? String {
                if j["isMeta"] as? Bool == true { return [] }
                if let kind = (j["origin"] as? [String: Any])?["kind"] as? String, kind != "human" { return [] }
                guard let shown = Self.typed(text) else { return [] }
                put(Item(id: uuid, role: shown.note ? "note" : "you", text: shown.text, at: at))
                return [uuid]
            }
            guard let blocks = content as? [[String: Any]] else { return [] }
            var out: [String] = []
            var texts: [String] = []
            var images = 0
            for b in blocks {
                switch b["type"] as? String {
                case "tool_result":
                    guard let id = b["tool_use_id"] as? String, var item = index[id].map({ items[$0] }) else { continue }
                    item.done = true
                    item.failed = b["is_error"] as? Bool == true
                    item.output = Self.resultText(b["content"])
                    put(item)
                    out.append(id)
                case "text":
                    if j["isMeta"] as? Bool == true { continue }
                    if let t = b["text"] as? String, let shown = Self.typed(t), !shown.note { texts.append(shown.text) }
                case "image":
                    if j["isMeta"] as? Bool != true { images += 1 }
                default:
                    continue
                }
            }
            if !texts.isEmpty || images > 0 {
                var text = texts.joined(separator: "\n\n")
                if images > 0 {
                    let mark = images == 1 ? "[Image]" : "[\(images) images]"
                    text = text.isEmpty ? mark : text + "\n" + mark
                }
                put(Item(id: uuid, role: "you", text: text, at: at))
                out.append(uuid)
            }
            return out
        }

        /// What you typed, as the phone shows it: slash commands as "/name args", the text
        /// without system reminders; nil for what the app or a hook added.
        static func typed(_ raw: String) -> (text: String, note: Bool)? {
            var t = raw
            if t.contains("<command-name>") {
                let name = between(t, "<command-name>", "</command-name>") ?? ""
                let args = between(t, "<command-args>", "</command-args>") ?? ""
                let line = (name.hasPrefix("/") ? name : "/" + name) + (args.isEmpty ? "" : " " + args)
                return line == "/" ? nil : (line, false)
            }
            for skip in ["<local-command-stdout>", "<local-command-stderr>", "<task-notification>", "<bash-stdout>", "<bash-stderr>", "Caveat: "] where t.hasPrefix(skip) {
                return nil
            }
            if t.hasPrefix("<bash-input>"), let cmd = between(t, "<bash-input>", "</bash-input>") { return ("! " + cmd, false) }
            while let r = t.range(of: "<system-reminder>"), let e = t.range(of: "</system-reminder>", range: r.upperBound..<t.endIndex) {
                t.removeSubrange(r.lowerBound..<e.upperBound)
            }
            t = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || t == "[Request interrupted by user]" || t == "[Request interrupted by user for tool use]" {
                return t.isEmpty ? nil : ("Stopped", true)
            }
            return (t, false)
        }

        static func between(_ s: String, _ a: String, _ b: String) -> String? {
            guard let r = s.range(of: a), let e = s.range(of: b, range: r.upperBound..<s.endIndex) else { return nil }
            return String(s[r.upperBound..<e.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        static func resultText(_ c: Any?) -> String {
            var s = ""
            if let str = c as? String { s = str }
            if let parts = c as? [[String: Any]] {
                s = parts.compactMap { p in p["type"] as? String == "text" ? p["text"] as? String : (p["type"] as? String == "image" ? "[Image]" : nil) }
                    .joined(separator: "\n")
            }
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return s.count > 1500 ? String(s.prefix(1500)) + "\n…" : s
        }

        /// "Read", "Bash", or for an MCP tool its own name ("list_issues").
        static func toolName(_ name: String) -> String {
            guard name.hasPrefix("mcp__") else { return name }
            return name.split(separator: "_", omittingEmptySubsequences: true).last.map(String.init) ?? name
        }

        static func detail(_ name: String, _ input: [String: Any]) -> String? {
            func s(_ k: String) -> String? { (input[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            func short(_ x: String?, _ n: Int = 240) -> String? {
                guard let x else { return nil }
                let one = x.split(whereSeparator: \.isNewline).first.map(String.init) ?? x
                let t = one.trimmingCharacters(in: .whitespaces)
                return t.count > n ? String(t.prefix(n)) + "…" : t
            }
            switch name {
            case "Bash": return short(s("command"))
            case "Read", "Write", "Edit", "MultiEdit": return s("file_path").map(SBPaths.tilde)
            case "NotebookEdit": return s("notebook_path").map(SBPaths.tilde)
            case "Grep": return short([s("pattern"), s("path").map(SBPaths.tilde)].compactMap { $0 }.joined(separator: "  in "))
            case "Glob": return short(s("pattern"))
            case "WebFetch": return short(s("url"))
            case "WebSearch": return short(s("query"))
            case "Task", "Agent": return short(s("description") ?? s("prompt"))
            case "Skill": return short(s("skill"))
            case "ToolSearch": return short(s("query"))
            case "TodoWrite": return (input["todos"] as? [Any]).map { "\($0.count) to-dos" }
            case "AskUserQuestion":
                let q = (input["questions"] as? [[String: Any]])?.first?["question"] as? String
                return short(q)
            default:
                // The first text argument says most (an MCP tool's query, title or id).
                for k in ["query", "title", "url", "path", "id", "name", "description"] { if let v = s(k) { return short(v) } }
                return input.values.compactMap { $0 as? String }.first.flatMap { short($0) }
            }
        }

        // MARK: Codex

        /// One line of a Codex file. Its item_completed events say what happened (a message, a
        /// command and its output); its response_item lines repeat the same, so they are left out.
        /// Older files have only user_message and agent_message events.
        private func parseCodex(_ line: Data, at pos: UInt64) -> [String] {
            // A quick look before decoding (a space after the colon or not: both are JSON).
            guard line.range(of: Data(#""event_msg""#.utf8)) != nil,
                  let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  j["type"] as? String == "event_msg", let p = j["payload"] as? [String: Any] else { return [] }
            let at = (j["timestamp"] as? String).flatMap(Self.anyDate) ?? 0
            switch p["type"] as? String {
            case "item_completed":
                guard let it = p["item"] as? [String: Any], let type = it["type"] as? String else { return [] }
                return codexItem(it, type: type, id: it["id"] as? String ?? "cx\(pos)", at: at)
            case "turn_aborted":
                let id = "cx-stop-" + ((p["turn_id"] as? String) ?? "\(pos)")
                put(Item(id: id, role: "note", text: "Stopped", at: at))
                return [id]
            case "user_message", "agent_message":
                guard !codexItems, let raw = p["message"] as? String else { return [] }
                let user = p["type"] as? String == "user_message"
                let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return [] }
                let id = "cx\(pos)"
                if user {
                    guard SBHistory.isPrompt(text), let shown = Self.typed(text), !shown.note else { return [] }
                    put(Item(id: id, role: "you", text: shown.text, at: at))
                } else {
                    put(Item(id: id, role: "ai", text: text, at: at))
                }
                return [id]
            default:
                return []
            }
        }

        private func codexItem(_ it: [String: Any], type: String, id: String, at: Double) -> [String] {
            func tool(_ name: String, _ detail: String?, output: String?, failed: Bool) -> [String] {
                var item = Item(id: id, role: "tool", at: at)
                item.tool = name
                item.detail = detail
                item.output = output.map { Self.resultText($0) }
                item.failed = failed
                item.done = true
                put(item)
                return [id]
            }
            let status = it["status"] as? String
            let bad = status == "failed" || status == "declined"
            switch type {
            case "UserMessage":
                var texts: [String] = []
                var images = 0
                for b in it["content"] as? [[String: Any]] ?? [] {
                    if let t = b["text"] as? String {
                        if SBHistory.isPrompt(t), let shown = Self.typed(t), !shown.note { texts.append(shown.text) }
                    } else if let bt = b["type"] as? String, bt.contains("image") {
                        images += 1
                    }
                }
                guard !texts.isEmpty || images > 0 else { return [] }
                var text = texts.joined(separator: "\n\n")
                if images > 0 {
                    let mark = images == 1 ? "[Image]" : "[\(images) images]"
                    text = text.isEmpty ? mark : text + "\n" + mark
                }
                put(Item(id: id, role: "you", text: text, at: at))
                return [id]
            case "AgentMessage":
                let text = (it["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return [] }
                put(Item(id: id, role: "ai", text: text, at: at))
                return [id]
            case "CommandExecution":
                // ["/bin/zsh", "-lc", "<the command>"]: the command is what the shell runs.
                let cmd = it["command"] as? [String] ?? []
                let shown = cmd.firstIndex(where: { $0 == "-lc" || $0 == "-c" }).flatMap { $0 + 1 < cmd.count ? cmd[$0 + 1] : nil }
                    ?? cmd.joined(separator: " ")
                let code = (it["exit_code"] as? NSNumber)?.intValue ?? 0
                return tool("Bash", Self.oneLine(shown), output: it["aggregated_output"] as? String, failed: bad || code != 0)
            case "McpToolCall":
                let args = it["arguments"] as? [String: Any] ?? [:]
                let result = it["result"] as? [String: Any]
                var output = result.map { Self.resultText($0["content"]) }
                if output == nil, let e = it["error"] { output = (e as? String) ?? ((e as? [String: Any])?["message"] as? String) }
                return tool(it["tool"] as? String ?? "Tool", Self.detail("", args), output: output,
                            failed: bad || result?["isError"] as? Bool == true)
            case "Extension":
                guard it["kind"] as? String == "web.search" else { return [] }
                return tool("WebSearch", Self.oneLine(it["query"] as? String), output: nil, failed: bad)
            case "FileChange":
                let paths = ((it["changes"] as? [String: Any]) ?? [:]).keys.sorted().map { SBPaths.tilde(Self.noScheme($0)) }
                let detail = paths.first.map { paths.count > 1 ? "\($0) and \(paths.count - 1) more" : $0 }
                let out = [it["stdout"] as? String, it["stderr"] as? String].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
                return tool("Edit", detail, output: out, failed: bad)
            case "ImageView":
                return tool("View image", (it["path"] as? String).map { SBPaths.tilde(Self.noScheme($0)) }, output: nil, failed: bad)
            case "ContextCompaction":
                put(Item(id: id, role: "note", text: "Conversation compacted", at: at))
                return [id]
            default:
                // Reasoning, sub-agents and waits are not shown.
                return []
            }
        }

        // MARK: Grok

        /// One line of Grok's chat_history.jsonl. Its lines have no ids or times: a line's place
        /// in the file is its id. Context Grok adds (synthetic_reason) is not something you said.
        private func parseGrok(_ line: Data, at pos: UInt64) -> [String] {
            guard let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let type = j["type"] as? String else { return [] }
            let id = "g\(pos)"
            switch type {
            case "user":
                guard j["synthetic_reason"] == nil, var t = SBHistory.textContent(j["content"]) else { return [] }
                if let q = Self.between(t, "<user_query>", "</user_query>") { t = q } else if !SBHistory.isPrompt(t) { return [] }
                guard let shown = Self.typed(t), !shown.note else { return [] }
                put(Item(id: id, role: "you", text: shown.text))
                return [id]
            case "assistant":
                var out: [String] = []
                let text = (SBHistory.textContent(j["content"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    put(Item(id: id, role: "ai", text: text))
                    out.append(id)
                }
                for tc in j["tool_calls"] as? [[String: Any]] ?? [] {
                    guard let tid = tc["id"] as? String else { continue }
                    let args = (tc["arguments"] as? String).flatMap(Self.decoded) as? [String: Any] ?? [:]
                    var item = index[tid].map { items[$0] } ?? Item(id: tid, role: "tool")
                    let shown = Self.grokTool(tc["name"] as? String ?? "Tool", args)
                    item.tool = shown.0
                    item.detail = shown.1
                    put(item)
                    out.append(tid)
                }
                return out
            case "tool_result":
                guard let tid = j["tool_call_id"] as? String, var item = index[tid].map({ items[$0] }) else { return [] }
                var text = SBHistory.textContent(j["content"]) ?? ""
                // Grok's command results start with "exit: <code>".
                if text.hasPrefix("exit: ") {
                    let first = text.prefix(while: { $0 != "\n" })
                    item.failed = Int(first.dropFirst(6).trimmingCharacters(in: .whitespaces)).map { $0 != 0 } ?? false
                    text = String(text.dropFirst(first.count))
                }
                text = Self.unwrapTag(text, "workspace_result")
                item.output = Self.resultText(text)
                item.done = true
                put(item)
                return [tid]
            case "backend_tool_call":
                let kind = j["kind"] as? [String: Any]
                guard kind?["tool_type"] as? String == "web_search", let tid = j["id"] as? String else { return [] }
                var item = Item(id: tid, role: "tool")
                item.tool = "WebSearch"
                item.detail = Self.oneLine((kind?["action"] as? [String: Any])?["query"] as? String)
                item.done = true
                put(item)
                return [tid]
            default:
                return []
            }
        }

        /// Grok's tool, with the name and the detail Claude's tool of that kind has.
        static func grokTool(_ name: String, _ a: [String: Any]) -> (String, String?) {
            func s(_ k: String) -> String? { (a[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            switch name {
            case "run_terminal_command": return ("Bash", oneLine(s("command")))
            case "read_file": return ("Read", s("target_file").map(SBPaths.tilde))
            case "write": return ("Write", s("file_path").map(SBPaths.tilde))
            case "search_replace": return ("Edit", s("file_path").map(SBPaths.tilde))
            case "grep": return ("Grep", oneLine([s("pattern"), s("path").map(SBPaths.tilde)].compactMap { $0 }.joined(separator: "  in ")))
            case "list_dir": return ("List", s("target_directory").map(SBPaths.tilde))
            case "web_fetch": return ("WebFetch", oneLine(s("url")))
            case "web_search": return ("WebSearch", oneLine(s("query")))
            case "todo_write": return ("TodoWrite", (a["todos"] as? [Any]).map { "\($0.count) to-dos" })
            case "ask_user_question":
                return ("AskUserQuestion", oneLine((a["questions"] as? [[String: Any]])?.first?["question"] as? String))
            case "use_tool":
                // An MCP tool: "github__search_repositories" is search_repositories.
                let tn = s("tool_name") ?? "use_tool"
                let short = tn.components(separatedBy: "__").last.map { $0.isEmpty ? tn : $0 } ?? tn
                return (short, detail("", a["tool_input"] as? [String: Any] ?? [:]))
            default:
                return (name, detail("", a))
            }
        }

        // MARK: Antigravity

        /// One step of Antigravity's transcript.jsonl. A PLANNER_RESPONSE step has the answer and
        /// the tool calls; the GENERIC steps after it are those calls' results, in order.
        private func parseAgy(_ line: Data) -> [String] {
            guard let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let type = j["type"] as? String else { return [] }
            let step = (j["step_index"] as? String) ?? (j["step_index"] as? NSNumber).map { "\($0)" } ?? UUID().uuidString
            let id = "a\(step)"
            let at = (j["created_at"] as? String).flatMap(Self.anyDate) ?? 0
            let content = j["content"] as? String ?? ""
            switch type {
            case "USER_INPUT":
                agyPending = []
                var t = content
                if let r = Self.between(t, "<USER_REQUEST>", "</USER_REQUEST>") { t = r }
                guard let shown = Self.typed(t), !shown.note else { return [] }
                put(Item(id: id, role: "you", text: shown.text, at: at))
                return [id]
            case "PLANNER_RESPONSE":
                agyPending = []
                var out: [String] = []
                let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    put(Item(id: id, role: "ai", text: text, at: at))
                    out.append(id)
                }
                for (n, tc) in (j["tool_calls"] as? [[String: Any]] ?? []).enumerated() {
                    let tid = "\(id)#\(n)"
                    var item = Item(id: tid, role: "tool", at: at)
                    let shown = Self.agyTool(tc["name"] as? String ?? "Tool", tc["args"] as? [String: Any] ?? [:])
                    item.tool = shown.0
                    item.detail = shown.1
                    put(item)
                    agyPending.append(tid)
                    out.append(tid)
                }
                return out
            case "GENERIC":
                guard !agyPending.isEmpty else { return [] }
                let tid = agyPending.removeFirst()
                guard var item = index[tid].map({ items[$0] }) else { return [] }
                let r = Self.agyResult(content)
                item.done = true
                if j["status"] as? String == "ERROR" {
                    item.failed = true
                    item.output = Self.resultText((j["error"] as? String).map { "Error: " + $0 } ?? r.text)
                } else {
                    item.failed = r.failed
                    item.output = Self.resultText(r.text)
                }
                put(item)
                return [tid]
            case "CHECKPOINT":
                put(Item(id: id, role: "note", text: "Conversation compacted", at: at))
                return [id]
            default:
                return []
            }
        }

        /// Antigravity's tool, with the name and the detail Claude's tool of that kind has. Its
        /// argument values are JSON in a string ("\"/path\"").
        static func agyTool(_ name: String, _ raw: [String: Any]) -> (String, String?) {
            var a: [String: Any] = [:]
            for (k, v) in raw { a[k] = (v as? String).flatMap(decoded) ?? v }
            func s(_ k: String) -> String? { (a[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            switch name {
            case "run_command": return ("Bash", oneLine(s("CommandLine")))
            case "read_file": return ("Read", s("Path").map(SBPaths.tilde))
            case "write_file": return ("Write", s("Path").map(SBPaths.tilde))
            case "edit_file": return ("Edit", s("Path").map(SBPaths.tilde))
            case "search_web": return ("WebSearch", oneLine(s("query")))
            case "invoke_subagent": return ("Agent", oneLine(s("Prompt") ?? s("TypeName")))
            default: return (name, detail("", a))
            }
        }

        /// A tool's result without the "Created At" and "Completed At" lines; failed when the
        /// command exited with a code that is not 0.
        static func agyResult(_ content: String) -> (text: String, failed: Bool) {
            var failed = false
            let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.hasPrefix("Created At: ") && !$0.hasPrefix("Completed At: ") }
            for l in lines.prefix(4) where l.hasPrefix("Command exited with code ") {
                let code = l.dropFirst("Command exited with code ".count).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
                failed = Int(code).map { $0 != 0 } ?? false
            }
            // "Command exited with code 0." and "Command output:" say nothing the item does not show.
            let shown = lines.enumerated().filter { n, l in
                !(n < 6 && (l == "Command output:" || (!failed && l.hasPrefix("Command exited with code "))))
            }.map(\.element)
            return (shown.joined(separator: "\n"), failed)
        }

        // MARK: Helpers for the other agents

        /// One line, at most `n` characters.
        static func oneLine(_ x: String?, _ n: Int = 240) -> String? {
            guard let x else { return nil }
            let one = x.split(whereSeparator: \.isNewline).first.map(String.init) ?? x
            let t = one.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { return nil }
            return t.count > n ? String(t.prefix(n)) + "…" : t
        }

        /// The value in a string that holds JSON.
        static func decoded(_ s: String) -> Any? {
            try? JSONSerialization.jsonObject(with: Data(s.utf8), options: [.fragmentsAllowed])
        }

        /// A path without "file://".
        static func noScheme(_ p: String) -> String { p.hasPrefix("file://") ? String(p.dropFirst(7)) : p }

        /// The text inside <tag …> … </tag>, when the text is wrapped in it.
        static func unwrapTag(_ s: String, _ tag: String) -> String {
            var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard t.hasPrefix("<\(tag)"), let gt = t.firstIndex(of: ">") else { return t }
            t = String(t[t.index(after: gt)...])
            if let r = t.range(of: "</\(tag)>", options: .backwards) { t = String(t[..<r.lowerBound]) }
            return t.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private static let isoPlain: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime]
            return f
        }()

        /// A time with or without fractions of a second.
        static func anyDate(_ s: String) -> Double? { date(s) ?? isoPlain.date(from: s)?.timeIntervalSince1970 }

        private static let iso: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f
        }()

        static func date(_ s: String) -> Double? { iso.date(from: s)?.timeIntervalSince1970 }
    }

    // MARK: Finding the file

    /// Agents whose conversation the phone can show.
    static let kinds = ["claude", "codex", "grok", "agy"]

    /// The end of a session's conversation, for the `switchboard` command (show): the same files
    /// the phone reads. Claude's is read here (another machine's comes here by sync); a Codex,
    /// Grok or Antigravity session on another machine is read there over ssh. Nil: no file yet.
    static func tail(kind: String, sid: String, machine: SBMachines.Machine?, last n: Int) -> [Item]? {
        guard kinds.contains(kind) else { return nil }
        let path: String?
        if kind == "claude" {
            path = SBBackground.transcriptPath(sid)
        } else if let machine {
            path = remoteFile(machine, kind: kind, sid: sid)
        } else {
            path = localFile(kind: kind, sid: sid)
        }
        guard let path else { return nil }
        let reader = Reader(path: path, kind: kind, machine: kind == "claude" ? nil : machine)
        return Array(reader.start().suffix(n))
    }

    /// The conversation as Markdown, for a hand-off to another agent (Continue in): every message
    /// the person wrote in full, the agent's messages (a very long one loses its middle), each tool
    /// call on one line. When it is longer than `budget`, the newest part stays: the older agent
    /// messages and tool calls go first, then the older messages of the person (they have a second
    /// budget of their own). A gap says that something is left out there.
    static func handOff(_ items: [Item], agent: String, budget: Int = 40_000) -> (text: String, cut: Bool) {
        func cut(_ t: String, _ n: Int) -> String {
            guard t.count > n else { return t }
            return String(t.prefix(n * 2 / 5)) + "\n\n[…]\n\n" + String(t.suffix(n * 3 / 5))
        }
        struct Part { var text: String; var you: Bool; var tool: Bool }
        let parts: [Part] = items.compactMap { i in
            switch i.role {
            case "you":
                let t = i.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : Part(text: "**User:**\n\n" + t, you: true, tool: false)
            case "ai":
                let t = i.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : Part(text: "**\(agent):**\n\n" + cut(t, 6000), you: false, tool: false)
            case "tool":
                var l = "- " + (i.tool ?? "Tool")
                if let d = Reader.oneLine(i.detail, 200) { l += ": `" + d.replacingOccurrences(of: "`", with: "'") + "`" }
                if i.failed { l += " (failed)" }
                return Part(text: l, you: false, tool: true)
            case "note":
                let t = i.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : Part(text: "_" + t + "_", you: false, tool: false)
            default:
                return nil
            }
        }
        var keep = [Bool](repeating: false, count: parts.count)
        var used = 0, usedYou = 0
        for n in parts.indices.reversed() {
            let len = parts[n].text.count + 2
            if used + len <= budget {
                keep[n] = true
                used += len
            } else if parts[n].you, usedYou + len <= budget {
                keep[n] = true
                usedYou += len
            }
        }
        var out = ""
        var gap = false
        var lastTool = false
        for (n, p) in parts.enumerated() {
            guard keep[n] else { gap = true; continue }
            if gap {
                out += (out.isEmpty ? "" : "\n\n") + "_[… left out: too long …]_"
                gap = false
                lastTool = false
            }
            if !out.isEmpty { out += p.tool && lastTool ? "\n" : "\n\n" }
            out += p.text
            lastTool = p.tool
        }
        return (out, keep.contains(false))
    }

    /// A conversation id as the agents write it (letters, digits, -): safe in a path and a shell command.
    static func safeID(_ sid: String) -> Bool {
        sid.count >= 8 && sid.count <= 80 && sid.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// The conversation's file on this Mac, by agent and conversation id. Codex, Grok and
    /// Antigravity keep theirs in the agents' home (SBBackground.agentHome).
    static func localFile(kind: String, sid: String) -> String? {
        if kind == "claude" { return SBBackground.transcriptPath(sid) }
        guard safeID(sid) else { return nil }
        let home = SBBackground.agentHome
        let fm = FileManager.default
        switch kind {
        case "agy":
            // transcript_full.jsonl: the same steps, whole. transcript.jsonl cuts long ones in the
            // middle ("<truncated 8153 bytes>"); older Antigravity versions write only that one.
            let logs = home + "/.gemini/antigravity-cli/brain/\(sid)/.system_generated/logs/"
            return [logs + "transcript_full.jsonl", logs + "transcript.jsonl"].first { fm.fileExists(atPath: $0) }
        case "grok":
            let root = home + "/.grok/sessions"
            for d in (try? fm.contentsOfDirectory(atPath: root)) ?? [] {
                let f = root + "/" + d + "/" + sid + "/chat_history.jsonl"
                if fm.fileExists(atPath: f) { return f }
            }
            return nil
        case "codex":
            return codexFile(home + "/.codex", sid)
        default:
            return nil
        }
    }

    nonisolated(unsafe) private static var codexPaths: [String: String] = [:]
    private static let pathLock = NSLock()

    /// A Codex conversation's file: sessions/YYYY/MM/DD/rollout-<time>-<id>.jsonl (or in
    /// archived_sessions). The days its id was made first, then every day, the newest first.
    private static func codexFile(_ root: String, _ sid: String) -> String? {
        let fm = FileManager.default
        pathLock.lock()
        let hit = codexPaths[sid]
        pathLock.unlock()
        if let hit, fm.fileExists(atPath: hit) { return hit }
        let suffix = "-\(sid).jsonl"
        func look(_ dir: String) -> String? {
            ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).first { $0.hasPrefix("rollout-") && $0.hasSuffix(suffix) }.map { dir + "/" + $0 }
        }
        func newestFirst(_ dir: String) -> [String] {
            ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.first?.isNumber == true }.sorted(by: >)
        }
        let sessions = root + "/sessions"
        var found: String?
        // Codex's ids start with the time they were made (UUID v7, ms): look in those days first.
        let made = uuid7Time(sid)
        if let made {
            let f = DateFormatter()
            f.dateFormat = "yyyy/MM/dd"
            for d in [0.0, -1, 1] where found == nil {
                found = look(sessions + "/" + f.string(from: Date(timeIntervalSince1970: made + d * 86400)))
            }
        }
        // A conversation made in the last two days has its file in one of those days, or none yet.
        if found == nil, made.map({ Date().timeIntervalSince1970 - $0 > 2 * 86400 }) ?? true {
            outer: for y in newestFirst(sessions) {
                for m in newestFirst(sessions + "/" + y) {
                    for d in newestFirst(sessions + "/" + y + "/" + m) {
                        if let f = look(sessions + "/" + y + "/" + m + "/" + d) { found = f; break outer }
                    }
                }
            }
        }
        if found == nil { found = look(root + "/archived_sessions") }
        if let found {
            pathLock.lock()
            codexPaths[sid] = found
            pathLock.unlock()
        }
        return found
    }

    /// When a version 7 UUID was made (its first 48 bits are milliseconds since 1970).
    static func uuid7Time(_ sid: String) -> Double? {
        let hex = sid.replacingOccurrences(of: "-", with: "")
        guard hex.count == 32, hex[hex.index(hex.startIndex, offsetBy: 12)] == "7",
              let ms = UInt64(hex.prefix(12), radix: 16) else { return nil }
        return Double(ms) / 1000
    }

    /// The conversation's file on another machine (one ssh call): its path there, from its home.
    /// Slow (the network): never on the main thread.
    static func remoteFile(_ m: SBMachines.Machine, kind: String, sid: String) -> String? {
        guard safeID(sid) else { return nil }
        let home = remoteHome(m)
        let patterns: [String]
        switch kind {
        case "codex": patterns = ["\(home)/.codex/sessions/*/*/*/rollout-*-\(sid).jsonl", "\(home)/.codex/archived_sessions/rollout-*-\(sid).jsonl"]
        case "grok": patterns = ["\(home)/.grok/sessions/*/\(sid)/chat_history.jsonl"]
        case "agy":
            // The whole transcript when Antigravity writes one (see localFile), else the cut one.
            let logs = "\(home)/.gemini/antigravity-cli/brain/\(sid)/.system_generated/logs/"
            guard let r = ssh(m, "ls \(logs)transcript_full.jsonl 2>/dev/null || ls \(logs)transcript.jsonl 2>/dev/null", timeout: 20), r.status == 0 else { return nil }
            let path = String(decoding: r.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return path.isEmpty || path.contains("\n") ? nil : path
        case "claude":
            // Claude's projects folder there is in the home folder (where ssh starts), or "projects".
            patterns = (m.projects.map { [SBMachines.shq($0)] } ?? [".claude*/projects"]).map { "\($0)/*/\(sid).jsonl" }
        default: return nil
        }
        guard let r = ssh(m, "ls -t " + patterns.joined(separator: " ") + " 2>/dev/null | head -1", timeout: 20), r.status == 0 else { return nil }
        let path = String(decoding: r.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty || path.contains("\n") ? nil : path
    }

    /// The folder there with the agents' .codex, .grok and .gemini, for its shell: "agent_home"
    /// in machines.json, else the home folder (where ssh starts).
    private static func remoteHome(_ m: SBMachines.Machine) -> String {
        guard var h = m.agent_home, !h.isEmpty, h != "~" else { return "." }
        if h.hasPrefix("~/") { h = String(h.dropFirst(2)) }
        return SBMachines.shq(h)
    }

    /// One ssh call: the file's size and its bytes from `from` (nil, or more than its size: a
    /// new file, its last `max` bytes, ~3 MB). `from` in the answer is where those bytes start.
    static func remoteRead(_ m: SBMachines.Machine, _ path: String, from: UInt64?,
                           max: UInt64 = Reader.firstReadRemote) -> (from: UInt64, data: Data)? {
        let script = "f=\(SBMachines.shq(path)); s=$(wc -c < \"$f\" 2>/dev/null | tr -d ' '); [ -n \"$s\" ] || exit 3; "
            + "o=\(from.map { String($0) } ?? "-1"); if [ \"$o\" -lt 0 ] || [ \"$o\" -gt \"$s\" ]; then o=$((s > \(max) ? s - \(max) : 0)); fi; "
            + "echo \"$s $o\"; if [ \"$s\" -gt \"$o\" ]; then tail -c +$((o + 1)) \"$f\" | head -c $((s - o)); fi; exit 0"
        guard let r = ssh(m, script, timeout: max > Reader.firstReadRemote ? 90 : 30), r.status == 0,
              let nl = r.out.firstIndex(of: 0x0A) else { return nil }
        let head = String(decoding: r.out[r.out.startIndex..<nl], as: UTF8.self).split(separator: " ")
        guard head.count == 2, let size = UInt64(head[0]), let o = UInt64(head[1]), o <= size else { return nil }
        let data = Data(r.out[r.out.index(after: nl)...])
        // Never more than the size it said (the file grows while it is read).
        return (o, data.count > Int(size - o) ? data.prefix(Int(size - o)) : data)
    }

    /// Run a command there with sh (whatever the login shell is) and wait for it. Its output.
    static func ssh(_ m: SBMachines.Machine, _ command: String, timeout: Double) -> (status: Int32, out: Data)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=6", "-o", "ControlPath=none", m.host, "--", "sh -c " + SBMachines.shq(command)]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        return (p.terminationStatus, data)
    }
}
