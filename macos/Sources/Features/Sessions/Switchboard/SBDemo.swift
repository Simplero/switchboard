import AppKit
import SwiftUI
import WebKit

/// Demo mode: for a video or a public link. Everything a camera can see comes from one file,
/// switchboard-demo.json, and nothing real shows: the sidebar, the panel above the terminal, the
/// conversation in place of the terminal, the review list, In this session, the Board and the Map.
///
/// Turn it on:
///   defaults write <bundle id> sessions.demo -bool true     (read at launch)
///   SWITCHBOARD_DEMO=1                                      (read at launch)
///   POST /sb/demo {"on": true|false}                        (for scripts; not kept)
/// Another file: {"file": "/path/demo.json"} with the POST, or the setting sessions.demo.file.
/// Its pictures are in the same folder as the file.
///
/// The real sessions keep running under it, and demo mode never writes to the real data files:
/// the Board, the Map, the cards' answers and the replies change only in memory here. No message
/// goes to any real session.
@MainActor
final class SBDemo: ObservableObject {
    static let shared = SBDemo()
    static let defaultsKey = "sessions.demo"
    static let fileKey = "sessions.demo.file"
    /// The bundled file and pictures (Pages/switchboard-demo*.…).
    static let bundledName = "switchboard-demo"

    @Published private(set) var on = false { didSet { Self.active = on } }
    /// The same as `on`, for code that is not on the main actor (a terminal's keys and focus, the
    /// Dock badge, notifications).
    nonisolated(unsafe) static var active = false
    /// One more each time demo mode turns on or off: work started before then (a card's delayed
    /// check-off) sees the number changed and does nothing.
    private(set) var gen = 0
    /// The demo session in front (its conversation shows in place of the terminal).
    @Published private(set) var openKey: String?

    /// The file it reads, and the folder of its pictures.
    private(set) var path = ""
    private(set) var folder = ""
    private var base: Double = 0

    private var rows: [[String: Any]] = []
    private var items: [[String: Any]] = []
    private var convs: [String: [[String: Any]]] = [:]
    private var board: [String: Any] = ["cols": [[String: Any]](), "cards": [String: Any](), "collapsed": [String]()]
    private var boardRev = 0
    private var mapPos: [String: Any] = [:]
    private var mapRev = 0
    private var top: [String: Any] = [:]
    private var jsonCache: String?
    private var reviewRev = 0

    private var now: Double { Date().timeIntervalSince1970 }

    static func isDemo(_ k: String?) -> Bool { k?.hasPrefix("demo:") == true }
    static func surface(of k: String) -> String { "demo-sf:" + k.dropFirst(5) }

    /// At launch (after the sessions are read): on when the setting or SWITCHBOARD_DEMO says so.
    func startup() {
        let env = ProcessInfo.processInfo.environment["SWITCHBOARD_DEMO"] ?? ""
        guard env == "1" || env == "true" || UserDefaults.standard.bool(forKey: Self.defaultsKey) else { return }
        _ = set(true)
    }

    /// Turn it on (read the file again) or off. The answer: whether it worked, and why not.
    func set(_ value: Bool, file: String? = nil) -> (ok: Bool, message: String) {
        var problem: String?
        if value {
            // A file that cannot be read still turns demo mode on, with no sessions: an empty
            // cover shows, never the real terminal.
            problem = load(file)
            if problem != nil { clear() }
            if !(openKey.map { k in rows.contains { $0["k"] as? String == k } } ?? false) {
                let front = (top["front"] as? String).map { "demo:" + $0 }
                openKey = rows.first { $0["k"] as? String == front }?["k"] as? String ?? rows.first?["k"] as? String
            }
            let was = on
            on = true
            gen += 1
            if !was { hideRealWindows() }
            refreshAll(changed: !was)
        } else {
            guard on else { return (true, "Demo mode is off.") }
            on = false
            gen += 1
            refreshAll(changed: true)
        }
        if let problem { return (false, "Demo mode is on with no sessions: \(problem)") }
        return (true, on ? "Demo mode is on: \(rows.count) sessions, \(items.count) cards, from \(path)." : "Demo mode is off.")
    }

    /// No demo data (the file could not be read).
    private func clear() {
        top = [:]
        rows = []; items = []; convs = [:]; mapPos = [:]
        board = ["cols": [[String: Any]](), "cards": [String: Any](), "collapsed": [String]()]
        boardRev += 1; mapRev += 1; reviewRev += 1
        openKey = nil
    }

    /// Popped-out browser windows that demo mode hid, to show again when it turns off.
    private var hiddenWindows: [NSWindow] = []
    /// The window and the view that had the keyboard when demo mode turned on: they get it back after.
    private weak var keyBefore: NSWindow?
    private weak var responderBefore: NSResponder?

    /// Demo mode turns on: what shows real sessions outside the main window goes away.
    private func hideRealWindows() {
        keyBefore = NSApp.keyWindow
        responderBefore = NSApp.keyWindow?.firstResponder
        // The browsers popped out into windows of their own (they show real pages).
        hiddenWindows = SessionsDocPanes.shared.browsers.values.compactMap { b in b.popped ? b.popWindow : nil }.filter(\.isVisible)
        for w in hiddenWindows { w.orderOut(nil) }
        // The quick terminal (a real terminal with no cover).
        if let ad = NSApp.delegate as? AppDelegate, ad.quickControllerInitialized, ad.quickController.visible {
            ad.quickController.animateOut()
        }
    }

    /// Demo mode turns on or off (also when it is read again): whatever floats over the window or
    /// runs in the background for one mode goes, before the keyboard moves. Every overlay closes:
    /// the Board, the Map, Changes and a File, an enlarged screenshot, a kit's video player,
    /// the enlarged stills on the review pages, the sidebar's menus. A review recording stops and
    /// its file is thrown away, and dictation stops: nothing is sent. A new overlay or recorder
    /// goes here too.
    private func resetTransientUI() {
        // In this session is the side pane, not an overlay: it stays (closing it would also change
        // its saved setting, SBLayout). With the Board or the Map gone it comes back, as after esc.
        if let t = SessionsDocPanes.shared.tool, t != SBToolPage.Kind.session.rawValue { SessionsDocPanes.shared.tool = nil }
        SBReviewZoom.current?.close()
        SBKitPlayer.current?.close()
        SBReviewRecorder.shared.discard()
        SBReviewDictation.shared.discard()
        SBReviewList.shared.closeOverlays()
        SessionsWeb.shared.webView.evaluateJavaScript("typeof closeLim === 'function' && closeLim()")
    }

    /// Every page and window shows the demo data now, or the real data again. `changed`: demo mode
    /// went from off to on, or from on to off (not read again while on).
    private func refreshAll(changed: Bool) {
        jsonCache = nil
        resetTransientUI()
        // No real terminal has the keyboard while demo mode is on; after, the session in front gets it back.
        for w in NSApp.windows {
            if on, w.firstResponder is Ghostty.SurfaceView { w.makeFirstResponder(nil) }
        }
        if !on {
            // Only pop-outs whose browser is still popped out (a session that ended meanwhile took its browser along).
            let live = Set(SessionsDocPanes.shared.browsers.values.compactMap { b in b.popped ? b.popWindow.map(ObjectIdentifier.init) : nil })
            for w in hiddenWindows where live.contains(ObjectIdentifier(w)) { w.orderFront(nil) }
            hiddenWindows = []
            // The window that had the keyboard before gets it back, and its view with it: else the
            // keys would go to the terminal behind a browser that looks in front.
            if let w = keyBefore, w.isVisible {
                if SBPaths.quiet { w.orderFront(nil) } else { w.makeKeyAndOrderFront(nil) }
                if let r = responderBefore as? NSView, r.window === w { w.makeFirstResponder(r) }
            }
            keyBefore = nil
            responderBefore = nil
            // After the demo conversation leaves the window (the next layout).
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                guard !self.on, let w = NSApp.keyWindow, let c = w.windowController as? BaseTerminalController, let v = c.focusedSurface,
                      w.firstResponder == nil || w.firstResponder === w else { return }
                w.makeFirstResponder(v)
            }
        }
        // The Board and the Map load again, so they keep nothing of the other mode.
        SessionsDocPanes.demoToggled()
        // The sidebar: no search results of the other mode, and the drafts of the real New session
        // form and reply box put away (and back after). Read again while on: only the search clears.
        stashDrafts(changed: changed)
        // The review pages put the real cards (their reply drafts) and settings away, or get them back.
        if changed { SBReviewList.shared.demoToggled(on) }
        SessionHistory.shared.demoChanged()
        (NSApp.delegate as? AppDelegate)?.demoDockBadgeChanged()
        Switchboard.shared.demoChanged()
        SessionsWeb.shared.setFocus(SessionsStore.shared.focusedSurfaceID)
        SessionsWeb.banner.refreshContext()
        SBReviewList.shared.pushAll()
        SessionsDocPanes.shared.pushTools()
        for c in TerminalController.all { c.demoTitleChanged() }
    }

    /// Demo on (from off): the sidebar's search and the drafts of the New session form and the reply
    /// box are put away in the pages, and the sidebar's settings are kept as they are (see
    /// sidebarSettings). Demo off: the drafts come back (the search stays empty), and the sidebar
    /// loads again with its real settings. Read again while on: only the search clears, so demo
    /// text is never kept as a real draft.
    private func stashDrafts(changed: Bool) {
        guard changed else {
            SessionsWeb.shared.webView.evaluateJavaScript("typeof clearSearch === 'function' && (clearSearch(), render())")
            return
        }
        let folder = ((top["folders"] as? [String])?.first ?? "~/code").replacingOccurrences(of: "'", with: "")
        if on {
            SessionsWeb.shared.webView.evaluateJavaScript(Self.sidebarSettingsOn + "if (typeof clearSearch === 'function'){ window.__sbDemoDraft = {m: nfMsg.value, n: nfName.value, f: nf.files.slice(), s: nf.sent, cwd: newCwd}; if (nf.open) closeNew(false); nfMsg.value = ''; nfName.value = ''; nf.files = []; nf.sent = null; newCwd = '\(folder)'; clearSearch(); render(); }")
        } else {
            SessionsWeb.shared.demoOff()
        }
        let conv = on
            ? "if (typeof input !== 'undefined'){ window.__sbDemoDraft = input.value; input.value = ''; input.dispatchEvent(new Event('input')); }"
            : "if (typeof input !== 'undefined'){ input.value = window.__sbDemoDraft || ''; window.__sbDemoDraft = null; input.dispatchEvent(new Event('input')); }"
        SessionsWeb.conv.webView.evaluateJavaScript(conv)
    }

    /// The sidebar keeps its settings (the login filter, visits, the order, folded groups, the
    /// columns…) in localStorage through `store.set`. While demo mode is on nothing is written
    /// there: `store.set` does nothing, and a copy of localStorage is kept in the page. Demo off
    /// writes the copy back and loads the page again, so every setting is the real one.
    static let sidebarSettingsOn = """
    if (typeof store === 'object' && !window.__sbDemoLS){
      const ls = {}; for (let i = 0; i < localStorage.length; i++){ const k = localStorage.key(i); ls[k] = localStorage.getItem(k); }
      window.__sbDemoLS = ls;
      store.__realSet = store.__realSet || store.set;
      store.set = function(){};
    }
    if (typeof loginFilter !== 'undefined') loginFilter = null;

    """

    /// Demo off, in the sidebar: localStorage as it was, and the New session form's draft (a JSON
    /// string, or "null") to put back after the page loads again. `store.set` stays off until the
    /// page loads again: the old page still holds demo keys (the order, visits) and would write them.
    static let sidebarSettingsOff = """
    (function(){
      const ls = window.__sbDemoLS;
      if (ls){ localStorage.clear(); for (const k in ls) localStorage.setItem(k, ls[k]); window.__sbDemoLS = null; }
      const d = window.__sbDemoDraft; window.__sbDemoDraft = null;
      return JSON.stringify(d || null);
    })()
    """

    /// After the sidebar loaded again at demo off: the New session form's draft comes back.
    static func sidebarDraftJS(_ draft: String) -> String {
        "if (typeof nfMsg !== 'undefined'){ const d = \(draft); if (d){ nfMsg.value = d.m || ''; nfName.value = d.n || ''; nf.files = d.f || []; nf.sent = d.s == null ? null : d.s; newCwd = d.cwd || newCwd; } }"
    }

    // MARK: Reading the file

    private func load(_ file: String?) -> String? {
        let want = file ?? UserDefaults.standard.string(forKey: Self.fileKey)
        let p = want.map { ($0 as NSString).expandingTildeInPath } ?? Bundle.main.path(forResource: Self.bundledName, ofType: "json")
        guard let p else { return "The demo file is not in the app." }
        guard let d = FileManager.default.contents(atPath: p) else { return "Cannot read \(p)." }
        guard let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return "\(p) is not a JSON object." }
        path = p
        folder = (p as NSString).deletingLastPathComponent
        base = now
        top = j
        build(j)
        return nil
    }

    /// Minutes ago → a time.
    private func ago(_ x: Any?, _ fallback: Double = 0) -> Int {
        Int(base - ((x as? NSNumber)?.doubleValue ?? fallback) * 60)
    }

    private func build(_ j: [String: Any]) {
        let cols = (j["columns"] as? [[String: Any]]) ?? [["id": "now", "name": "Now", "color": "blue"]]
        let colByID = Dictionary(cols.compactMap { c in (c["id"] as? String).map { ($0, c) } }, uniquingKeysWith: { a, _ in a })
        var cards: [String: Any] = [:]
        var pos: [String: Any] = [:]
        rows = []
        convs = [:]
        let sessions = (j["sessions"] as? [[String: Any]]) ?? []
        for (i, s) in sessions.enumerated() {
            guard let id = s["id"] as? String, !id.isEmpty else { continue }
            let k = "demo:" + id
            let agent = s["agent"] as? String ?? "claude"
            let st = s["state"] as? String ?? "info"
            let la = ago(s["minutesAgo"], Double(i * 3 + 1))
            let login = s["login"] as? String ?? "Work"
            let ld = "~/.claude-" + login.lowercased().replacingOccurrences(of: " ", with: "-")
            let col = (s["column"] as? String).flatMap { colByID[$0] }
            let now = s["now"] as? String ?? ""
            let fresh = s["new"] as? Bool == true
            func n(_ x: Any?) -> Any { x ?? NSNull() }
            let machine = (s["machine"] as? String).flatMap { $0.isEmpty || $0 == "mac" ? nil : $0 }
            var r: [String: Any] = [
                "k": k, "n": s["name"] as? String ?? id, "c": "Work", "lb": s["labels"] as? [String] ?? [],
                "lk": [[String]](), "gl": s["goal"] as? String ?? "", "op": [[String]](), "bp": false,
                "bn": s["where"] as? String ?? "", "bc": NSNull(), "bt": [Any](), "bl": [Any](), "bd": false, "ba": 0, "pr": [Any](),
                "lg": agent == "claude" ? login : (["codex": "Codex", "grok": "Grok", "agy": "Antigravity"][agent] ?? agent),
                "ld": agent == "claude" ? ld as Any : NSNull(), "a": agent,
                "st": st, "u": s["urgent"] as? Bool == true, "ns": now, "t": s["title"] as? String ?? "",
                "sd": s["said"] as? String ?? now, "lm": "", "lma": 0, "wl": st == "working" ? now : "",
                "ws": "demo-ws:" + id, "sf": "demo-sf:" + id, "nt": 0, "o": true, "pk": false,
                "la": la, "ca": 0, "cr": NSNull(), "cwd": s["folder"] as? String ?? "~/code/" + id, "br": s["branch"] as? String ?? id,
                "rm": NSNull(), "rp": [Any](), "art": [Any](), "be": "ghostty", "el": false, "ar": false, "aa": 0, "was": NSNull(),
                "nsn": ["question", "permission", "review"].contains(st) ? la : 0,
                "fa": fresh ? la : 0, "vs": fresh ? 0 : Int(base),
                "pn": NSNull(), "pc": NSNull(), "pri": s["priority"] as? Bool == true,
                "bk": n(col.map { ["n": $0["name"] as? String ?? "Column", "c": $0["color"] as? String ?? "gray", "i": $0["id"] as? String ?? ""] }),
                "mv": NSNull(), "mvm": false, "ml": NSNull(), "mvr": NSNull(),
                "m": n(machine),
                "ow": NSNull(), "tx": false, "md": n(s["model"] as? String), "wt": NSNull(),
                "uc": n((s["uncommitted"] as? NSNumber)?.intValue), "rw": 0, "ss": s["status"] as? String ?? "",
            ]
            if agent == "shell" { r["lg"] = NSNull() }
            rows.append(r)
            if let c = col?["id"] as? String { cards[k] = ["col": c, "pos": Double(i), "at": la, "note": s["note"] as? String ?? ""] }
            if let p = s["map"] as? [NSNumber], p.count == 2 { pos[k] = ["x": p[0].intValue, "y": p[1].intValue, "t": la] }
            convs[k] = turns(s["conversation"] as? [[String: Any]] ?? [], end: Double(la), id: id)
        }
        board = ["cols": cols, "cards": cards, "collapsed": [String]()]
        boardRev += 1
        mapPos = pos
        mapRev += 1
        items = ((j["cards"] as? [[String: Any]]) ?? []).enumerated().compactMap { i, c in card(c, i) }
        reviewRev += 1
    }

    /// The conversation's turns: {"you"}, {"ai"}, {"tool", "detail", "failed"}, {"note"}, each with
    /// "minutesAgo" or spread over the last minutes before the session's last activity.
    private func turns(_ list: [[String: Any]], end: Double, id: String) -> [[String: Any]] {
        var out: [[String: Any]] = []
        // A turn with no time of its own: between the turns before and after it that have one.
        let given: [Double?] = list.map { t in (t["minutesAgo"] as? NSNumber).map { base - $0.doubleValue * 60 } }
        func time(_ i: Int) -> Double {
            if let t = given[i] { return t }
            var a = i - 1; while a >= 0 && given[a] == nil { a -= 1 }
            var b = i + 1; while b < given.count && given[b] == nil { b += 1 }
            let ta = a >= 0 ? given[a]! : (b < given.count ? given[b]! : end) - Double(i + 1) * 60
            let tb = b < given.count ? given[b]! : max(end, ta + 60)
            return ta + (tb - ta) * Double(i - a) / Double(b - a)
        }
        for (i, t) in list.enumerated() {
            let at = time(i)
            var o: [String: Any] = ["id": "\(id)#\(i)", "at": Int(at)]
            if let x = t["you"] as? String { o["r"] = "you"; o["x"] = x }
            else if let x = t["ai"] as? String { o["r"] = "ai"; o["x"] = x }
            else if let x = t["note"] as? String { o["r"] = "note"; o["x"] = x }
            else if let x = t["tool"] as? String {
                o["r"] = "tool"; o["x"] = ""; o["tn"] = x; o["td"] = t["detail"] as? String ?? ""
                o["te"] = t["failed"] as? Bool == true; o["tok"] = t["running"] as? Bool != true
                if let out = t["output"] as? String { o["to"] = out }
            } else { continue }
            out.append(o)
        }
        return out
    }

    private func card(_ c: [String: Any], _ i: Int) -> [String: Any]? {
        guard let title = c["title"] as? String, let s = c["session"] as? String else { return nil }
        let t = ago(c["minutesAgo"], Double(i * 4 + 2))
        var o: [String: Any] = ["id": c["id"] as? String ?? "demo-\(i)", "k": "demo:" + s, "title": title,
                                "kind": c["kind"] as? String ?? "review", "status": c["status"] as? String ?? "open",
                                "created": t, "updated": t, "feedback": [Any]()]
        for f in ["check", "note", "url"] { if let v = c[f] as? String { o[f] = v } }
        for f in ["ship", "build", "later"] { if let v = c[f] as? Bool { o[f] = v } }
        if let shot = c["shot"] as? String, !shot.contains("/") { o["shot"] = "sbreview://shot/\(shot)" }
        return o
    }

    // MARK: For the pages

    private func rowsNow() -> [[String: Any]] {
        var waiting: [String: Int] = [:]
        for it in items where Self.waits(it) {
            waiting[it["k"] as? String ?? "", default: 0] += 1
        }
        return rows.map { r in
            var r = r
            r["rw"] = waiting[r["k"] as? String ?? ""] ?? 0
            return r
        }
    }

    /// What the sidebar, the panel and the conversation page get (in place of Switchboard.publish's).
    func pagesJSON() -> String {
        if let c = jsonCache { return c }
        let logins = (top["logins"] as? [[String: Any]]) ?? [["name": "Work", "week": 38], ["name": "Team", "week": 61]]
        var loginList: [[String: Any]] = []
        var use: [String: Any] = [:]
        for l in logins {
            let name = l["name"] as? String ?? "Work"
            let d = "~/.claude-" + name.lowercased().replacingOccurrences(of: " ", with: "-")
            // Two logins with the same folder (Work and work): the first one counts.
            guard use[d] == nil else { continue }
            loginList.append(["d": d, "lg": name])
            var u: [String: Any] = ["at": Int(base)]
            if let p = (l["week"] as? NSNumber)?.intValue {
                let reset = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: base + ((l["resetHours"] as? NSNumber)?.doubleValue ?? 52) * 3600))
                u["wk"] = ["p": p, "r": reset]
                // A week that went up evenly to today's use.
                u["hist"] = (0...12).map { i -> [Int] in [Int(base) - (12 - i) * 43200, p * i / 12] }
            }
            if let h = (l["fiveHour"] as? NSNumber)?.intValue { u["h5"] = ["p": h] }
            u["se"] = NSNull(); u["out"] = NSNull()
            use[d] = u
        }
        let agents = (top["agents"] as? [[String: Any]]) ?? []
        let ause: [[String: Any]] = agents.map { a in
            let id = a["id"] as? String ?? "codex"
            var o: [String: Any] = ["id": id, "n": a["name"] as? String ?? id, "pr": a["name"] as? String ?? id, "at": Int(base)]
            if let p = (a["week"] as? NSNumber)?.intValue {
                o["wk"] = ["p": p, "r": ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: base + 3 * 86400))]
            }
            return o
        }
        let machines = (top["machines"] as? [[String: Any]]) ?? [["name": "mac", "cores": 16, "load": 3.1], ["name": "om01", "cores": 32, "load": 9.4]]
        var open: [String: Int] = [:]
        for r in rows { open[(r["m"] as? String) ?? "mac", default: 0] += 1 }
        let mload: [[String: Any]] = machines.map { m in
            let n = m["name"] as? String ?? "mac"
            let c = (m["cores"] as? NSNumber)?.intValue ?? 8
            let l = (m["load"] as? NSNumber)?.doubleValue ?? 1
            let mt = (m["memory"] as? NSNumber)?.doubleValue ?? 64
            return ["n": n, "c": c, "l": [l, l * 0.9, l * 0.8], "at": Int(base), "mt": mt, "ma": mt * 0.4, "st": 0, "su": 0, "mp": 1, "s": open[n] ?? 0]
        }
        let p: [String: Any] = [
            "v": 1, "at": Int(now), "hub": NSNull(),
            "classes": ["Management", "Brain", "Work", "Machine"], "labels": ["later", "ui", "security", "review"],
            "boardCols": ((board["cols"] as? [[String: Any]]) ?? []).compactMap { c in (c["id"] as? String).map { ["i": $0, "n": c["name"] as? String ?? "Column"] } },
            "spares": Dictionary(loginList.map { ($0["d"] as? String ?? "", ["lg": $0["lg"] ?? "", "ready": true, "warming": false] as [String: Any]) }, uniquingKeysWith: { a, _ in a }),
            "logins": loginList, "folders": (top["folders"] as? [String]) ?? ["~/code/simplero"], "tmux": false,
            "machines": machines.compactMap { m -> [String: Any]? in
                guard let n = m["name"] as? String, n != "mac" else { return nil }
                return ["n": n, "ok": true, "msg": ""]
            },
            "s": rowsNow(), "ot": [Any](), "grp": [Any](), "use": use,
            "lfull": [String](), "lroom": NSNull(), "lout": [String](), "lmw": [String: Any](),
            "ause": ause, "dep": [Any](), "orph": [Any](),
            "peers": [Any](), "peerOpen": NSNull(), "peerSignIn": false, "mload": mload,
        ]
        let d = (try? JSONSerialization.data(withJSONObject: p)) ?? Data("{}".utf8)
        let s = String(decoding: d, as: UTF8.self)
        jsonCache = s
        return s
    }

    /// The panel above the terminal: about the demo session in front, with no real tab or terminal.
    func bannerContext() -> [String: Any] {
        var ctx: [String: Any] = ["surfaces": openKey.map { [Self.surface(of: $0)] } ?? [], "tabs": [Any](),
                                  "conv": openKey.map { [$0] } ?? [], "board": boardSummary]
        if openKey == nil { ctx["surfaces"] = [String]() }
        return ctx
    }

    private var boardSummary: [String: Any] {
        let cols = ((board["cols"] as? [[String: Any]]) ?? []).compactMap { c -> [String: String]? in
            guard let id = c["id"] as? String, id != SBBoard.pinned else { return nil }
            return ["id": id, "name": c["name"] as? String ?? "Column", "color": c["color"] as? String ?? "gray"]
        }
        var cards: [String: String] = [:]
        for (k, v) in (board["cards"] as? [String: Any]) ?? [:] {
            guard let c = v as? [String: Any] else { continue }
            cards[k] = c["hidden"] as? Bool == true ? "" : c["col"] as? String ?? ""
        }
        return ["cols": cols, "cards": cards]
    }

    /// The terminal "in front" for the pages: the demo session's.
    var frontSurface: String { openKey.map(Self.surface(of:)) ?? "" }

    /// The Board's and the Map's extra data.
    func toolExtra(_ kind: SBToolPage.Kind) -> [String: Any] {
        var extra: [String: Any] = ["board": board, "boardRev": boardRev, "front": frontSurface, "now": Int(now)]
        if kind == .map { extra["map"] = ["pos": mapPos]; extra["mapRev"] = mapRev }
        return extra
    }

    /// The Board page changed the board (a drag, a new column): kept here only.
    func saveBoard(_ state: [String: Any]) {
        boardRev += 1
        guard state["cols"] is [Any] else { return }
        board = state
        // The sidebar's Board column on each row follows.
        let cols = Dictionary(((state["cols"] as? [[String: Any]]) ?? []).compactMap { c in (c["id"] as? String).map { ($0, c) } }, uniquingKeysWith: { a, _ in a })
        let cards = (state["cards"] as? [String: Any]) ?? [:]
        for i in rows.indices {
            let k = rows[i]["k"] as? String ?? ""
            let c = cards[k] as? [String: Any]
            if let id = c?["col"] as? String, c?["hidden"] as? Bool != true, let col = cols[id] {
                rows[i]["bk"] = ["n": col["name"] as? String ?? "Column", "c": col["color"] as? String ?? "gray", "i": id]
            } else { rows[i]["bk"] = NSNull() }
            rows[i]["pri"] = c?["prio"] as? Bool == true
        }
        changed(tools: false)
    }

    func saveMap(_ state: [String: Any]) {
        mapRev += 1
        mapPos = (state["pos"] as? [String: Any]) ?? mapPos
    }

    /// The pages show the change.
    private func changed(tools: Bool = true, review: Bool = false) {
        // Never over the real sessions.
        guard on else { return }
        jsonCache = nil
        let json = pagesJSON()
        SessionsWeb.shared.setData(json)
        SessionsWeb.banner.setData(json)
        SessionsWeb.conv.setData(json)
        SessionsWeb.banner.refreshContext()
        if review { SBReviewList.shared.pushAll() }
        if tools { SessionsDocPanes.shared.pushTools() }
    }

    // MARK: Going to a demo session

    /// A click on a demo row (or ⌘↑ ⌘↓, the Board, the Map, a card): its conversation shows.
    func open(_ k: String) {
        guard rows.contains(where: { $0["k"] as? String == k }) else { return }
        if SessionsDocPanes.shared.tool.map({ $0 == SBToolPage.Kind.board.rawValue || $0 == SBToolPage.Kind.map.rawValue }) == true {
            SessionsDocPanes.shared.tool = nil
        }
        openKey = k
        SessionsWeb.shared.setFocus(nil)
        SessionsWeb.banner.refreshContext()
        SessionsWeb.conv.show(k)
        SBReviewList.shared.pushAll()
        SessionsDocPanes.shared.pushTools()
    }

    /// ⌘↑ ⌘↓: the demo session before or after the one in front, in the sidebar's order.
    func step(_ delta: Int, order nav: [String]) {
        let keys = rows.compactMap { $0["k"] as? String }
        let inNav = nav.filter { keys.contains($0) }
        let order = inNav.isEmpty ? keys : inNav
        guard !order.isEmpty else { return }
        let cur = openKey.flatMap { order.firstIndex(of: $0) } ?? (delta > 0 ? -1 : order.count)
        open(order[(cur + delta + order.count) % order.count])
    }

    // MARK: The conversation page

    func convItems(_ k: String, fresh: Bool) -> [String: Any] {
        guard let list = convs[k] else { return ["k": k, "items": [Any](), "none": "This session has no conversation yet."] }
        // Not fresh: the last items (the page keeps what it has by id, and adds a reply sent here).
        return ["k": k, "items": fresh ? list : Array(list.suffix(3)), "fresh": fresh]
    }

    /// The reply box: nothing goes to a terminal. The reply joins the conversation here.
    func convSend(_ k: String, _ text: String) -> [String: Any] {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, convs[k] != nil else { return ["ok": true, "message": ""] }
        let n = convs[k]?.count ?? 0
        convs[k]?.append(["id": "\(k)#you\(n)", "r": "you", "x": t, "at": Int(now)])
        return ["ok": true, "message": "Sent"]
    }

    /// Search: the demo sessions whose name or status has the words.
    func search(_ q: String) -> [String: Any] {
        let words = q.lowercased().split(separator: " ").map(String.init)
        let hits = rowsNow().filter { r in
            let hay = ((r["n"] as? String ?? "") + " " + (r["ss"] as? String ?? "") + " " + (r["gl"] as? String ?? "")).lowercased()
            return !words.isEmpty && words.allSatisfy { hay.contains($0) }
        }
        return ["s": hits, "p": [Any]()]
    }

    // MARK: The review list

    /// The same rule as the real list (SBReviewList.waitsOnYou): open reviews, decisions and shares.
    var waiting: Int { items.filter(Self.waits).count }

    private static func waits(_ it: [String: Any]) -> Bool {
        SBReviewList.waitsOnYou(status: it["status"] as? String ?? "", kind: it["kind"] as? String ?? "", later: it["later"] as? Bool == true)
    }

    func reviewPage() -> [String: Any] {
        var sessions: [String: Any] = [:]
        for r in rows {
            guard let k = r["k"] as? String else { continue }
            sessions[k] = ["n": r["n"] as? String ?? "Session", "m": r["m"] as? String ?? "", "o": true]
        }
        return ["rev": reviewRev, "now": Int(now), "items": items, "sessions": sessions, "front": openKey ?? "",
                "zoom": true, "rec": ["busy": false], "dict": ["busy": false]]
    }

    /// A card's button or box on a review page. Nothing goes to a session: the card animates and
    /// is checked off here, in memory.
    func review(_ body: [String: Any], web: WKWebView) {
        let op = body["op"] as? String ?? ""
        let id = body["id"] as? String ?? ""
        switch op {
        case "hello":
            SBReviewList.shared.attach(web)
        case "check":
            setStatus(id, body["on"] as? Bool != false ? "done" : "open", by: "you")
        case "later":
            update(id) { $0["later"] = body["on"] as? Bool != false ? true : nil }
        case "open":
            if let k = body["k"] as? String { open(k) }
        case "feedback", "answer", "ship", "build", "quick":
            let text: String
            switch op {
            case "answer": text = "You picked \(body["label"] as? String ?? "")"
            case "ship": text = "Ship it!"
            case "build": text = "Build it!"
            case "quick":
                guard let l = SBReviewList.quickLabel(body["what"] as? String ?? "") else { return }
                text = l
            default: text = body["text"] as? String ?? ""
            }
            // As a real send (SBReviewList.sendFeedback): "Sending…", then sent, and the card goes
            // to "With the session" (status feedback), the same for every button and the reply box.
            // Demo mode turned off (or on again) meanwhile: nothing more happens.
            let g = gen
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard self.on, g == self.gen else { return }
                self.update(id) { it in
                    var fb = it["feedback"] as? [[String: Any]] ?? []
                    fb.append(["at": Int(self.now), "text": text, "sent": true])
                    it["feedback"] = Array(fb.suffix(30))
                    it["status"] = "feedback"
                    it["doneBy"] = nil
                }
                SBReviewPane.sent(web, id, true, "Sent")
            }
        case "zoom":
            let files = body["files"] as? [String] ?? []
            SBReviewZoom.show(files: files, at: (body["i"] as? NSNumber)?.intValue ?? 0, from: web)
        case "dock":
            SBReviewPane.shared.setDocked(true)
        case "float":
            SBReviewPane.shared.setFloating(true)
        default:
            // Links, the recorder, dictation, pasted files, the server mark: nothing in a demo.
            break
        }
    }

    private func update(_ id: String, _ f: (inout [String: Any]) -> Void) {
        guard on, let i = items.firstIndex(where: { $0["id"] as? String == id }) else { return }
        f(&items[i])
        items[i]["updated"] = Int(now)
        reviewRev += 1
        changed(review: true)
    }

    private func setStatus(_ id: String, _ status: String, by: String) {
        update(id) { it in
            it["status"] = status
            if status == "done" { it["doneBy"] = by } else { it["doneBy"] = nil }
        }
    }

    /// A demo picture (sbreview://shot/<name>), from the demo file's folder.
    func shotPath(_ name: String) -> String? {
        guard on, !name.contains("/"), !name.hasPrefix(".") else { return nil }
        let p = folder + "/" + name
        return FileManager.default.fileExists(atPath: p) ? p : nil
    }

    // MARK: Keys

    /// Demo mode: may this key act? The keys that only change what shows do: the sidebar (⌘S), the
    /// Board (⌘⇧B), the Map (⌘⇧I), the review list (⌘⇧L), In this session (⌘I), search (⌘O ⌘P),
    /// the columns (⌘1 ⌘2), ⌘ arrows, and the editing keys of a text field. Every other ⌘ or ⌃ key
    /// is dropped: it could close, start or type into a real session (⌘⇧W, ⌥⌘N, ⌘T, ⌘W, ⌘⇧O…).
    static func allows(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = e.charactersIgnoringModifiers?.lowercased() ?? ""
        // Plain typing (with ⇧ or ⌥ too): to the page that has the keyboard. No terminal can have it.
        if !mods.contains(.command) && !mods.contains(.control) { return true }
        // ⌃ and a letter: a text field's caret keys (⌃A ⌃E…). Not ⌃1…⌃9 (the pins) or ⌃⇥ (the tabs).
        if mods == .control || mods == [.control, .shift] { return key.count == 1 && key.first!.isLetter }
        if mods == .command {
            if (123...126).contains(e.keyCode) { return true }
            return ["s", "i", "o", "p", "1", "2", "a", "c", "v", "x", "z", "q", "h", "m", "`"].contains(key)
        }
        if mods == [.command, .shift] { return ["b", "i", "l", "z"].contains(key) }
        return false
    }

    // MARK: For checks (GET /sb/demo)

    func check() -> [String: Any] {
        var o: [String: Any] = ["on": on, "path": path, "open": openKey ?? NSNull(), "sessions": rows.count, "cards": items.count]
        // Whether a real terminal has the keyboard in any window (never while demo mode is on).
        o["terminalHasKeyboard"] = NSApp.windows.contains { $0.firstResponder is Ghostty.SurfaceView }
        o["gen"] = gen
        // The tool page over the window (Board, Map…), and how many cards wait on you (the pane's count).
        o["tool"] = SessionsDocPanes.shared.tool ?? NSNull()
        o["waiting"] = SBReviewPane.shared.waiting
        // The visible windows: title, whether it has the keyboard, and which view has it.
        o["windows"] = NSApp.windows.filter(\.isVisible).map { w in
            ["title": w.title, "key": w.isKeyWindow, "responder": SessionsAPI.responderName(w.firstResponder)] as [String: Any]
        }
        if on {
            o["names"] = rows.compactMap { $0["n"] as? String }
            o["cardStates"] = items.map { ["id": $0["id"] ?? "", "kind": $0["kind"] ?? "", "status": $0["status"] ?? ""] }
        }
        return o
    }
}


/// Demo mode with no demo session to show: a plain cover over the terminal, so the real one never shows.
struct SBDemoCover: View {
    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            Text("No demo session").foregroundStyle(.secondary)
        }
    }
}
