import AppKit
import Combine
import SwiftUI
import WebKit

// The browser of a session: on the right of the terminal, from the top of the window to the
// bottom. Every link the session's terminal opens, and every link you click in the panel or
// ⌘-click in the terminal, opens as a tab here (sign-in pages still go to your own browser).
//
// - Tabs: web pages on the left, Simplero Docs on the right (amber, with a page sign ▤).
// - Toolbar: back, forward, reload, the address (a web address, or words to search for),
//   Note (⌘J), Bigger (⌘\), Pop out.
// - The sticky note: the session's text, then yours ("You"). It sits in a column of its own on
//   the left of the page, so it never covers the page; drag it onto the page to put it there,
//   and back to the left edge to put it in its column again. The session writes it with
//   `switchboard-open URL --note "…"` and reads it with `switchboard-note`.
// - Bigger: the terminal folds into a thin rail with the session's state; ⌘\ brings it back.
// - Pop out: the browser, its tabs and its note go into a window of their own.
//
// Each session keeps its own tabs and note, also after a restart (browser.json in Switchboard's
// data folder).

// MARK: - One session's browser

@MainActor
final class SessionBrowser: ObservableObject {
    /// The session (TerminalController.sessionsWorkspace).
    let ws: String
    /// The session's key (claude:<id>), for the saved tabs. "ws:<id>" until it is known.
    var key: String

    @Published private(set) var tabs: [DocPage] = [] {
        didSet { if tabs.isEmpty != oldValue.isEmpty { SessionsDocPanes.shared.layoutChanged() } }
    }
    @Published private(set) var front: DocPage?
    /// Bigger: the terminal folds into a thin rail.
    @Published private(set) var big = false { didSet { if big != oldValue { SessionsDocPanes.shared.layoutChanged() } } }

    /// Bigger or Smaller (⌘\). Bigger: the terminal is out of sight, so the page takes the
    /// keyboard. Smaller: the browser keeps the keyboard when it had it.
    func setBig(_ on: Bool) {
        guard on != big, !(on && (popped || !isOpen)) else { return }
        let had = hasKeyboardInSession
        big = on
        if on || had { focusPage() }
    }
    /// The browser is in a window of its own.
    @Published private(set) var popped = false { didSet { SessionsDocPanes.shared.layoutChanged() } }

    // The sticky note: the session's part, your part ("You"), when the session wrote it, and
    // where it sits (points from the top right corner of the page).
    @Published var noteAgent = "" { didSet { if noteAgent != oldValue { changed() } } }
    @Published var noteYou = "" { didSet { if noteYou != oldValue { changed() } } }
    @Published var noteAt: Double = 0
    @Published var noteShown = false { didSet { if noteShown != oldValue { SessionsDocPanes.shared.layoutChanged(); changed() } } }
    @Published var noteFolded = false { didSet { if noteFolded != oldValue { SessionsDocPanes.shared.layoutChanged(); changed() } } }
    /// The note sits in its column on the left of the page (the start), not over the page.
    @Published var noteDocked = true { didSet { if noteDocked != oldValue { SessionsDocPanes.shared.layoutChanged(); changed() } } }
    @Published var notePos = CGPoint(x: 18, y: 18)
    /// The note is being dragged (its place is not held inside the page meanwhile).
    var draggingNote = false

    /// Tabs you closed, last one last (⌘⇧T opens it again).
    private var closedTabs: [(url: URL, doc: Bool)] = []
    /// The address fields (one per place the browser shows; the one in the window the page is in counts).
    let addressFields = NSHashTable<NSTextField>.weakObjects()
    /// The places the page shows (one per window); a note dropped on the page goes into the one in front.
    let pageHolders = NSHashTable<BrowserPageHolder>.weakObjects()
    private(set) var popWindow: NSWindow?
    private var popDelegate: PopOutDelegate?

    /// The note over the page is a view of its own (so it stays over the web view, and a
    /// picture of the window can draw it last).
    lazy var noteView: NSHostingView<StickyNoteView> = {
        let v = NSHostingView(rootView: StickyNoteView(browser: self, docked: false))
        v.appearance = NSAppearance(named: .aqua)   // a sticky note is yellow paper, also in dark mode
        v.wantsLayer = true
        v.layer?.masksToBounds = false
        v.layer?.shadowColor = NSColor.black.cgColor
        v.layer?.shadowOpacity = 0.35
        v.layer?.shadowRadius = 14
        v.layer?.shadowOffset = CGSize(width: 0, height: -8)
        return v
    }()

    /// The note in its column on the left of the page.
    lazy var dockView: NSHostingView<StickyNoteView> = {
        let v = NSHostingView(rootView: StickyNoteView(browser: self, docked: true))
        v.appearance = NSAppearance(named: .aqua)
        return v
    }()

    /// The note that shows now: in its column, or over the page.
    var activeNoteView: NSView { noteDocked ? dockView : noteView }

    /// The width of the note's column (0 while the note is over the page or hidden). Folded,
    /// the column is only the note's top bar, turned on its side.
    var noteColumnWidth: CGFloat {
        guard isOpen, noteShown, noteDocked else { return 0 }
        return noteFolded ? Self.foldedColumn : Self.noteColumn
    }
    static let noteColumn: CGFloat = 296
    static let foldedColumn: CGFloat = 34

    init(ws: String, key: String) {
        self.ws = ws
        self.key = key
    }

    /// The browser shows: it has at least one tab.
    var isOpen: Bool { !tabs.isEmpty }

    /// The tabs in the order the tab row shows them: web pages, then Docs.
    var shownTabs: [DocPage] { tabs.filter { !$0.isDoc } + tabs.filter { $0.isDoc } }

    var sessionName: String {
        Switchboard.shared.entry(key)?.name ?? SessionsStore.shared.payload?.s.first { $0.k == key }?.n ?? "This session"
    }

    /// The session's row in the sidebar's data.
    func sessionItem(_ p: SidebarPayload?) -> SessionItem? {
        p?.s.first { $0.k == key && $0.isOpen } ?? p?.s.first { $0.k == key }
    }

    // MARK: Tabs

    func add(_ page: DocPage, after: DocPage? = nil, show: Bool = true) {
        page.browser = self
        if let after, let i = tabs.firstIndex(where: { $0 === after }) { tabs.insert(page, at: i + 1) } else { tabs.append(page) }
        if show || front == nil { front = page }
        changed()
    }

    /// Open a link as a tab. A tab that shows the same page already comes to the front and loads
    /// it again (the session opens it again after a change).
    func open(_ url: URL, show: Bool = true) {
        if let same = tabs.first(where: { Self.samePage($0.url, url) }) {
            if show { front = same }
            same.load(url)
            changed()
            return
        }
        let page = DocPage()
        page.isDoc = SessionsDocPanes.isDoc(url)
        add(page, show: show)
        page.load(url)
    }

    private static func samePage(_ a: URL?, _ b: URL) -> Bool {
        guard let a else { return false }
        let cut = { (u: URL) in u.absoluteString.split(separator: "#", maxSplits: 1).first.map(String.init) ?? u.absoluteString }
        return cut(a) == cut(b)
    }

    func select(_ page: DocPage) {
        guard tabs.contains(where: { $0 === page }) else { return }
        front = page
        page.loadIfPending()
        changed()
    }

    /// A new empty tab, with the keyboard in the address field (⌘T, +).
    func newTab() {
        let page = DocPage()
        add(page)
        if popped { popWindow?.makeKeyAndOrderFront(nil) }
        focusAddress()
    }

    func close(_ page: DocPage) {
        guard let i = tabs.firstIndex(where: { $0 === page }) else { return }
        remember(page)
        let order = shownTabs
        let j = order.firstIndex { $0 === page } ?? 0
        let hadKeyboard = page.webView.window.map { hasKeyboard(in: $0) } ?? false
        retire(page)
        tabs.remove(at: i)
        if front === page {
            // The tab on its right comes to the front, else the one on its left.
            let rest = order.filter { $0 !== page }
            front = rest.isEmpty ? nil : rest[min(j, rest.count - 1)]
            front?.loadIfPending()
            if hadKeyboard, front != nil { focusPage() }
        }
        if tabs.isEmpty { lastTabClosed() }
        changed()
    }

    /// Close every tab: the browser closes (its note stays for the session).
    func closeAll() {
        guard !tabs.isEmpty else { return }
        for p in shownTabs { remember(p); retire(p) }
        tabs = []
        front = nil
        lastTabClosed()
        changed()
    }

    func closeOthers(_ keep: DocPage) {
        for p in tabs where p !== keep { remember(p); retire(p) }
        tabs = tabs.filter { $0 === keep }
        front = keep
        keep.loadIfPending()
        changed()
    }

    /// ⌘⇧T: the tab you closed last opens again.
    func reopenClosed() {
        guard let last = closedTabs.popLast() else { return }
        let page = DocPage()
        page.isDoc = last.doc
        add(page)
        page.load(last.url)
    }

    private func remember(_ page: DocPage) {
        guard let u = page.url, u.absoluteString != "about:blank" else { return }
        closedTabs.append((u, page.isDoc))
        if closedTabs.count > 30 { closedTabs.removeFirst() }
    }

    private func retire(_ page: DocPage) {
        page.webView.stopLoading()
        page.webView.removeFromSuperview()
        page.browser = nil
    }

    /// The last tab closed: the browser closes, and the terminal has the keyboard again.
    private func lastTabClosed() {
        big = false
        if popped { popIn() }
        focusTerminal()
    }

    /// The pages of a session that is gone (its tabs stay saved for when it runs again).
    func discard() {
        if popped { popIn() }
        for p in tabs { retire(p) }
        tabs = []
        front = nil
        noteView.removeFromSuperview()
        dockView.removeFromSuperview()
    }

    /// What you typed in the address field: a web address, or words to search for.
    func go(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let url = Self.address(t)
        if let page = front {
            page.load(url)
        } else {
            let page = DocPage()
            add(page)
            page.load(url)
        }
        focusPage()
    }

    /// "us.simplero.6.test/admin" → https://…; "localhost:3000" → http://…; words → a Google search.
    nonisolated static func address(_ t: String) -> URL {
        if let u = URL(string: t), let s = u.scheme?.lowercased(), ["http", "https", "file", "about", "data"].contains(s) { return u }
        let host = String(t.split(separator: "/", maxSplits: 1).first ?? "")
        let bare = host.split(separator: ":").first.map(String.init) ?? host
        let local = ["localhost", "127.0.0.1", "0.0.0.0"].contains(bare.lowercased())
        if !t.contains(" "), local || (bare.contains(".") && Double(bare) == nil && !bare.hasPrefix(".") && !bare.hasSuffix(".")),
           let u = URL(string: (local ? "http://" : "https://") + t) {
            return u
        }
        var c = URLComponents(string: "https://www.google.com/search")!
        c.queryItems = [URLQueryItem(name: "q", value: t)]
        return c.url!
    }

    // MARK: Bigger, pop out

    func popOut() {
        if popped { popWindow?.makeKeyAndOrderFront(nil); return }
        guard isOpen else { return }
        big = false
        let main = SessionsAPI.windows(ofWorkspace: ws).first ?? SessionsAPI.mainWindow()
        let size = NSSize(width: min(1200, (main?.frame.width ?? 1400) * 0.7), height: min(900, (main?.frame.height ?? 1000) * 0.8))
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.title = "\(sessionName) · browser"
        w.minSize = NSSize(width: 480, height: 360)
        let host = NSHostingView(rootView: BrowserPaneView(browser: self, popped: true))
        w.contentView = host
        if let main {
            let f = main.frame
            w.setFrameOrigin(NSPoint(x: f.midX - size.width / 2, y: f.midY - size.height / 2))
        } else {
            w.center()
        }
        let d = PopOutDelegate(self)
        w.delegate = d
        popDelegate = d
        popWindow = w
        popped = true
        // The pages leave the session window, so the window of their own takes them.
        for p in tabs { p.webView.removeFromSuperview() }
        noteView.removeFromSuperview()
        dockView.removeFromSuperview()
        if SBPaths.quiet { w.orderFront(nil) } else { w.makeKeyAndOrderFront(nil) }
        changed()
    }

    /// Back into the session (also when you close the window of its own).
    func popIn() {
        guard popped else { return }
        let w = popWindow
        popWindow = nil
        w?.delegate = nil
        popDelegate = nil
        for p in tabs where p.webView.window === w { p.webView.removeFromSuperview() }
        if noteView.window === w { noteView.removeFromSuperview() }
        if dockView.window === w { dockView.removeFromSuperview() }
        w?.contentView = nil
        w?.orderOut(nil)
        popped = false
        changed()
    }

    // MARK: Keyboard

    /// The keyboard is in this browser in that window: a page, the address field, the find
    /// field or the note.
    func hasKeyboard(in w: NSWindow) -> Bool {
        guard let r = w.firstResponder else { return false }
        if let v = r as? NSView {
            if let web = (v as? DocWebView) ?? v.enclosingDocWebView, tabs.contains(where: { $0.webView === web }) { return true }
            if v.isDescendant(of: noteView) || v.isDescendant(of: dockView) { return true }
        }
        // A text field's editor: the address field or the find field.
        if let f = (r as? NSTextView)?.delegate as? NSTextField {
            if addressFields.contains(f) || tabs.contains(where: { $0.findFields.contains(f) }) { return true }
        }
        return false
    }

    /// The keyboard is in this browser in one of the session's windows.
    private var hasKeyboardInSession: Bool {
        SessionsAPI.windows(ofWorkspace: ws).contains { $0.isKeyWindow && hasKeyboard(in: $0) }
    }

    /// The address field takes the keyboard, with its text selected (⌘L). The field may come a
    /// moment later (the browser just opened): try again for half a second.
    func focusAddress(tries: Int = 15) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let fields = self.addressFields.allObjects.filter { $0.window != nil }
            let place = self.front?.webView.window
            let f = fields.first { $0.window === place && $0.window?.isKeyWindow == true }
                ?? fields.first { $0.window?.isKeyWindow == true } ?? fields.first { $0.window === place } ?? fields.first
            guard let f, let w = f.window, tries < 15 || place != nil || self.front == nil else {
                if tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { self.focusAddress(tries: tries - 1) } }
                return
            }
            w.makeFirstResponder(f)
            f.currentEditor()?.selectAll(nil)
        }
    }

    /// The page in front takes the keyboard.
    func focusPage() {
        DispatchQueue.main.async { [weak self] in
            guard let web = self?.front?.webView, let w = web.window else { return }
            w.makeFirstResponder(web)
        }
    }

    /// The session's terminal takes the keyboard (esc in the address field, the last tab closed).
    func focusTerminal() {
        // Bigger hides the terminal: it comes back first.
        if big { big = false }
        let windows = SessionsAPI.windows(ofWorkspace: ws)
        let w = windows.first { $0.isKeyWindow } ?? windows.first { $0 === $0.tabGroup?.selectedWindow } ?? windows.first
        guard let w, let c = w.windowController as? BaseTerminalController, let v = c.focusedSurface else { return }
        if popWindow?.isKeyWindow == true { SessionsAPI.bringForward(w) }
        c.focusSurface(v)
        w.makeFirstResponder(v)
    }

    // MARK: The note

    /// The session wrote its note (switchboard-open --note): it shows, unfolded.
    func setNote(_ text: String) {
        noteAgent = text.trimmingCharacters(in: .whitespacesAndNewlines)
        noteAt = Date().timeIntervalSince1970
        noteShown = true
        noteFolded = false
        changed()
    }

    /// The note as the session reads it (switchboard-note): its part, then yours.
    var noteText: String {
        var out = noteAgent
        if !out.isEmpty { out += "\n\n" }
        return out + "You:\n" + noteYou + "\n"
    }

    /// ⌘J: the note shows and takes the keyboard; again (while it has the keyboard) it hides.
    func toggleNote() {
        if noteShown && !noteFolded && noteHasKeyboard {
            noteShown = false
            focusPage()
            return
        }
        noteShown = true
        noteFolded = false
        if popped { popWindow?.makeKeyAndOrderFront(nil) }
        focusNote()
    }

    var noteHasKeyboard: Bool {
        let note = activeNoteView
        guard let r = note.window?.firstResponder as? NSView else { return false }
        return r.isDescendant(of: note)
    }

    /// You dropped the note at a place on the screen (`grab`: where you held its top bar, from
    /// its top left corner). On the page: it stays there, over the page. Left of the page (on
    /// its column, or past the page's left edge): back into its column.
    /// `grab` nil: the note was over the page already (it only goes back into its column).
    func dropNote(atScreen p: NSPoint, grab: CGPoint?) {
        let place = front?.webView.window
        guard let holder = pageHolders.allObjects.first(where: { $0.window != nil && $0.window === place })
                ?? pageHolders.allObjects.first(where: { $0.window?.isKeyWindow == true }),
              let w = holder.window else { return }
        let local = holder.convert(w.convertPoint(fromScreen: p), from: nil)   // flipped: from the top left
        if local.x < 0 {
            noteDocked = true
        } else if let grab, holder.bounds.contains(local) {
            let left = local.x - grab.x, top = local.y - grab.y
            notePos = CGPoint(x: holder.bounds.width - left - 280, y: top)
            noteDocked = false
        }
        changed()
    }

    /// Your part of the note takes the keyboard. The note may join the page a moment later.
    func focusNote(tries: Int = 15) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            var texts: [NSTextView] = []
            var stack: [NSView] = [self.activeNoteView]
            while let v = stack.popLast() {
                if let t = v as? NSTextView { texts.append(t) } else { stack += v.subviews.reversed() }
            }
            // The views in order: the session's part first, yours last.
            texts.sort { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
            guard let t = texts.last, let w = t.window else {
                self.objectWillChange.send()
                if tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { self.focusNote(tries: tries - 1) } }
                return
            }
            w.makeFirstResponder(t)
            t.setSelectedRange(NSRange(location: (t.string as NSString).length, length: 0))
        }
    }

    // MARK: Saving

    /// Something changed that is saved (tabs, the tab in front, the note): save soon.
    func changed() {
        BrowserStore.shared.scheduleSave()
    }

    var state: [String: Any] {
        let kept = shownTabs.filter { $0.url != nil && $0.url?.absoluteString != "about:blank" }
        var d: [String: Any] = [
            "tabs": kept.map { ["u": $0.url?.absoluteString ?? "", "t": $0.title, "d": $0.isDoc] as [String: Any] },
            "at": Date().timeIntervalSince1970,
            "note": ["a": noteAgent, "you": noteYou, "at": noteAt, "shown": noteShown, "fold": noteFolded,
                     "dock": noteDocked, "px": Double(notePos.x), "py": Double(notePos.y)] as [String: Any],
        ]
        if let f = front, let i = kept.firstIndex(where: { $0 === f }) { d["f"] = i }
        return d
    }

    /// The tabs and note saved for this session. Only the tab in front loads now; the others
    /// load when you first look at them.
    func restore(_ st: [String: Any]) {
        let rows = (st["tabs"] as? [[String: Any]]) ?? []
        for r in rows {
            guard let s = r["u"] as? String, let u = URL(string: s) else { continue }
            let page = DocPage()
            page.isDoc = r["d"] as? Bool ?? SessionsDocPanes.isDoc(u)
            page.setPending(u, title: r["t"] as? String ?? "")
            page.browser = self
            tabs.append(page)
        }
        let order = shownTabs
        if !order.isEmpty { front = order[min(max(0, st["f"] as? Int ?? 0), order.count - 1)] }
        front?.loadIfPending()
        if let n = st["note"] as? [String: Any] {
            noteAgent = n["a"] as? String ?? ""
            noteYou = n["you"] as? String ?? ""
            noteAt = (n["at"] as? NSNumber)?.doubleValue ?? 0
            noteShown = n["shown"] as? Bool ?? false
            noteFolded = n["fold"] as? Bool ?? false
            noteDocked = n["dock"] as? Bool ?? true
            notePos = CGPoint(x: (n["px"] as? NSNumber)?.doubleValue ?? 18, y: (n["py"] as? NSNumber)?.doubleValue ?? 18)
        }
    }
}

/// The pop-out window closed: the browser goes back into the session (nothing is lost).
private final class PopOutDelegate: NSObject, NSWindowDelegate {
    weak var browser: SessionBrowser?
    init(_ b: SessionBrowser) { browser = b }
    func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.browser?.popIn() } }
    }
}

// MARK: - Saved tabs and notes (browser.json)

@MainActor
final class BrowserStore {
    static let shared = BrowserStore()
    static var path: String { SBPaths.data + "/browser.json" }
    /// Session key → its tabs and note.
    private(set) var saved: [String: [String: Any]] = [:]
    private var pending: DispatchWorkItem?

    private init() {
        guard let d = FileManager.default.contents(atPath: Self.path),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: [String: Any]] else { return }
        // A session not seen for 30 days lets go of its tabs.
        let cutoff = Date().timeIntervalSince1970 - 30 * 86400
        saved = j.filter { (($0.value["at"] as? NSNumber)?.doubleValue ?? 0) > cutoff }
    }

    func scheduleSave() {
        pending?.cancel()
        let w = DispatchWorkItem { MainActor.assumeIsolated { BrowserStore.shared.saveNow() } }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w)
    }

    func saveNow() {
        pending?.cancel()
        pending = nil
        let panes = SessionsDocPanes.shared
        for b in panes.browsers.values {
            if b.key.hasPrefix("ws:"), let k = panes.sessionKey(b.ws) { b.key = k }
            guard !b.key.hasPrefix("ws:") else { continue }   // not known yet: nothing to come back to
            let st = b.state
            let keep = !((st["tabs"] as? [Any]) ?? []).isEmpty || !b.noteAgent.isEmpty || !b.noteYou.isEmpty
            saved[b.key] = keep ? st : nil
        }
        guard let d = try? JSONSerialization.data(withJSONObject: saved, options: [.sortedKeys]) else { return }
        let path = Self.path
        SBFiles.queue.async { _ = SBFiles.writeAtomic(d, path) }
    }
}

// MARK: - All sessions' browsers

extension SessionsDocPanes {
    /// The browser of a session. `create: false` gives one only when it has saved tabs or a note.
    func browser(_ ws: String, create: Bool) -> SessionBrowser? {
        if let b = browsers[ws] { return b }
        let key = sessionKey(ws)
        let saved = key.flatMap { BrowserStore.shared.saved[$0] }
        guard create || saved != nil else { return nil }
        let b = SessionBrowser(ws: ws, key: key ?? "ws:" + ws)
        if let saved { b.restore(saved) }
        browsers[ws] = b
        return b
    }

    /// The browser of a window: a session window's, or a pop-out window's own.
    func browser(in w: NSWindow?) -> SessionBrowser? {
        guard let w else { return nil }
        if let b = browsers.values.first(where: { $0.popWindow === w }) { return b }
        guard let ws = (w.windowController as? TerminalController)?.sessionsWorkspace else { return nil }
        return browsers[ws]
    }

    /// The key of the session in a set of windows: its agent's row, else its shell's.
    func sessionKey(_ ws: String) -> String? {
        let ids = Set(SessionsAPI.windows(ofWorkspace: ws).flatMap {
            ($0.windowController as? BaseTerminalController)?.surfaceTree.root?.leaves().map { $0.id.uuidString } ?? []
        })
        guard !ids.isEmpty, let all = SessionsStore.shared.payload?.s else { return nil }
        let rows = all.filter { $0.isOpen && ids.contains($0.sf ?? "") }
        return (rows.first { $0.a != "shell" } ?? rows.first)?.k
    }

    /// A browser opened, closed, got bigger or popped out: the windows lay out again.
    func layoutChanged() { objectWillChange.send() }

    /// Once a second: the session in front gets its saved tabs back, and the browsers of
    /// sessions that are gone let go of their pages.
    func browserTick() {
        if let ws = Self.shownSession, browsers[ws] == nil { _ = browser(ws, create: false) }
        for (ws, b) in browsers where SessionsAPI.windows(ofWorkspace: ws).isEmpty {
            BrowserStore.shared.saveNow()
            b.discard()
            browsers[ws] = nil
        }
    }

    /// A link opens as a tab here: a web page that is not a sign-in page.
    nonisolated static func belongsInBrowser(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && !isSignInPage(url)
    }

    /// A sign-in page (Claude, Codex, Google, GitHub, Grok…, any OAuth page, a sign-in answer to
    /// a program on this Mac): it opens in your own browser, where you are signed in and where
    /// the program that waits for the answer expects it.
    nonisolated static func isSignInPage(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let path = url.path.lowercased(), query = (url.query ?? "").lowercased()
        if path.contains("oauth") || path.contains("authorize") || query.contains("redirect_uri=") { return true }
        let signInHosts = ["accounts.google.com", "auth.openai.com", "login.microsoftonline.com", "appleid.apple.com",
                           "accounts.x.ai", "auth.x.ai"]
        if signInHosts.contains(host) { return true }
        if host == "github.com" && (path.hasPrefix("/login") || path.hasPrefix("/session")) { return true }
        if host == "claude.ai" || host.hasSuffix(".claude.ai") || host == "anthropic.com" || host.hasSuffix(".anthropic.com") {
            if path.hasPrefix("/login") || path.hasPrefix("/magic-link") || path.hasPrefix("/cli") { return true }
        }
        if host == "x.ai" || host.hasSuffix(".x.ai") {
            if path.contains("sign-in") || path.contains("signin") || path.contains("login") { return true }
        }
        if ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host),
           path.contains("callback") || query.contains("code=") || query.contains("token=") { return true }
        return false
    }

    /// The browser's keys. Letters by the character the layout types (never the key code: on
    /// Dvorak the keys sit elsewhere). True when the key was the browser's.
    ///   ⌘L   open the browser, the keyboard in the address field
    ///   ⌘\   Bigger / Smaller
    ///   ⌘J   show the note with the keyboard in it; again, hide it
    ///   ⌘T ⌘W ⌘⇧T   new tab, close the tab, open the last closed tab again: only while the
    ///        browser has the keyboard (else they stay Ghostty's: new tab, close)
    func handleKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard mods == .command || mods == [.command, .shift] else { return false }
        guard let w = event.window ?? NSApp.keyWindow else { return false }
        // The Board covers the window and has its own keys.
        if tool == SBToolPage.Kind.board.rawValue { return false }
        let popB = browsers.values.first { $0.popWindow === w }
        guard let ws = popB?.ws ?? (w.windowController as? TerminalController)?.sessionsWorkspace else { return false }
        let b = popB ?? browsers[ws]
        let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let inBrowser = b?.hasKeyboard(in: w) ?? false
        if mods == [.command, .shift] {
            guard ch == "t", inBrowser, let b else { return false }
            if !event.isARepeat { b.reopenClosed() }
            return true
        }
        switch ch {
        case "l":
            if event.isARepeat { return true }
            guard let b = b ?? browser(ws, create: true) else { return false }
            // In this session (⌘I) or Changes is over the browser: the browser comes back.
            if tool != nil { tool = nil }
            if b.isOpen {
                if b.popped { b.popWindow?.makeKeyAndOrderFront(nil) }
                b.focusAddress()
            } else {
                b.newTab()
            }
            return true
        case "\\":
            guard let b, b.isOpen, !b.popped else { return false }
            if !event.isARepeat { b.setBig(!b.big) }
            return true
        case "j":
            guard let b, b.isOpen else { return false }
            if !event.isARepeat { b.toggleNote() }
            return true
        case "t":
            guard inBrowser, let b else { return false }
            if !event.isARepeat { b.newTab() }
            return true
        case "w":
            guard inBrowser, let b else { return false }
            if !event.isARepeat, let f = b.front { b.close(f) }
            return true
        default:
            return false
        }
    }
}

extension SessionsAPI {
    /// The session of a terminal, by its tty ("ttys012" or "/dev/ttys012").
    static func session(ofTTY raw: String?) -> String? {
        let tty = (raw ?? "").replacingOccurrences(of: "/dev/", with: "")
        guard !tty.isEmpty else { return nil }
        let term = terminalList().first { $0.tty.hasSuffix("/" + tty) || $0.tty == tty }
        return term.flatMap { surface(id: $0.id) }
            .flatMap { BaseTerminalController.controller(owning: $0) as? TerminalController }?.sessionsWorkspace
    }

    /// For checks: a session's browser as it is now.
    static func browserState(_ ws: String, window: NSWindow?) -> [String: Any] {
        guard let b = SessionsDocPanes.shared.browsers[ws] else { return ["open": false, "tabs": []] }
        let tabs: [[String: Any]] = b.shownTabs.map { p in
            ["title": p.name, "url": p.url?.absoluteString ?? "", "doc": p.isDoc, "front": p === b.front,
             "loading": p.loading, "loaded": p.webView.url != nil, "favicon": p.favicon != nil]
        }
        let web = b.front?.webView
        let keyWindow = b.popWindow?.isKeyWindow == true ? b.popWindow : window
        return [
            "open": b.isOpen, "key": b.key, "tabs": tabs, "big": b.big, "popped": b.popped,
            "pop_frame": b.popWindow.map { [$0.frame.minX, $0.frame.minY, $0.frame.width, $0.frame.height] } ?? [],
            "page_window": web?.window === b.popWindow && b.popped ? "popout" : web?.window === window ? "session" : web?.window == nil ? "none" : "other",
            "page_frame": web.map { w in let f = w.convert(w.bounds, to: nil); return [f.minX, f.minY, f.width, f.height] } ?? [],
            "note": ["agent": b.noteAgent, "you": b.noteYou, "at": b.noteAt, "shown": b.noteShown, "folded": b.noteFolded,
                     "docked": b.noteDocked, "column": b.noteColumnWidth, "pos": [b.notePos.x, b.notePos.y],
                     "frame": { let v = b.activeNoteView; guard v.window != nil else { return [] as [CGFloat] }
                                let f = v.convert(v.bounds, to: nil); return [f.minX, f.minY, f.width, f.height] }(),
                     "text": b.noteText],
            "keyboard": keyWindow.map { b.hasKeyboard(in: $0) ? (b.noteHasKeyboard ? "note" : (($0.firstResponder as? NSTextView)?.delegate is AddressTextField ? "address" : "browser")) : SessionsAPI.responderName($0.firstResponder) } ?? "nothing",
            "saved": BrowserStore.shared.saved[b.key] != nil,
        ]
    }

    /// A picture of a window as you see it. Web views and terminals come out blank when a window
    /// draws itself into a picture, so each is drawn in from its own picture, and the notes over
    /// the pages last.
    static func windowPicture(_ window: NSWindow, done: @escaping @MainActor (Data?) -> Void) {
        guard let root = window.contentView?.superview ?? window.contentView else { done(nil); return }
        // The sidebar, the panel and the browser's page sit in the window in front. A test copy is
        // never the active app: move them into this window first, as its coming to the front does.
        var stack0: [NSView] = [root]
        while let v = stack0.popLast() {
            if let h = v as? SessionsWebHolder { h.adopt() }
            else if let h = v as? BrowserPageHolder { h.adopt() }
            else if let h = v as? NoteDockHolder { h.adopt() }
            else { stack0 += v.subviews }
        }
        root.layoutSubtreeIfNeeded()
        // The pages need a moment to draw in their new place.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            MainActor.assumeIsolated { picture(root, done: done) }
        }
    }

    private static func picture(_ root: NSView, done: @escaping @MainActor (Data?) -> Void) {
        guard let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { done(nil); return }
        root.cacheDisplay(in: root.bounds, to: rep)
        var webs: [WKWebView] = [], terms: [Ghostty.SurfaceView] = [], notes: [NSView] = []
        var stack: [NSView] = [root]
        while let v = stack.popLast() {
            if v.isHidden || v.bounds.width < 1 || v.bounds.height < 1 { continue }
            if let w = v as? WKWebView { webs.append(w); continue }
            if let t = v as? Ghostty.SurfaceView { terms.append(t); continue }
            if SessionsDocPanes.shared.browsers.values.contains(where: { $0.noteView === v || $0.dockView === v }) { notes.append(v); continue }
            stack += v.subviews
        }
        let rect = { (v: NSView) in v.convert(v.bounds, to: root) }
        // Only what shows: a view under another one (the terminal under Bigger) stays out.
        let shows = { (v: NSView) -> Bool in
            let r = rect(v)
            return [NSPoint(x: r.midX, y: r.midY), NSPoint(x: r.minX + 4, y: r.maxY - 4), NSPoint(x: r.maxX - 4, y: r.minY + 4)]
                .contains { p in root.hitTest(p).map { $0 === v || $0.isDescendant(of: v) } ?? false }
        }
        webs = webs.filter(shows)
        terms = terms.filter(shows)
        var shots: [(NSRect, NSImage)] = []
        let group = DispatchGroup()
        for web in webs {
            group.enter()
            let r = rect(web)
            web.takeSnapshot(with: nil) { img, _ in
                if let img { shots.append((r, img)) }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            MainActor.assumeIsolated {
                guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { done(nil); return }
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = ctx
                for (r, img) in shots { img.draw(in: r) }
                for t in terms {
                    if let png = drawnPicture(t), let img = NSImage(data: png) { img.draw(in: rect(t)) }
                }
                for n in notes {
                    guard let nr = n.bitmapImageRepForCachingDisplay(in: n.bounds) else { continue }
                    n.cacheDisplay(in: n.bounds, to: nr)
                    let img = NSImage(size: n.bounds.size)
                    img.addRepresentation(nr)
                    img.draw(in: rect(n))
                }
                NSGraphicsContext.restoreGraphicsState()
                done(rep.representation(using: .png, properties: [:]))
            }
        }
    }
}

// MARK: - Colors (from the design; light mode has its own)

private func rgb(_ v: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
}

private func dyn(_ light: UInt32, _ dark: UInt32) -> Color {
    Color(nsColor: NSColor(name: nil) { a in rgb(a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light) })
}

private enum BP {
    static let strip = dyn(0xE4E4E9, 0x18181D)
    static let tab = dyn(0xD6D6DC, 0x24242B)
    static let tabOn = dyn(0xF7F7F9, 0x2B2B33)
    static let tabText = dyn(0x55555F, 0xA9A9B4)
    static let tabTextOn = dyn(0x17171A, 0xFFFFFF)
    static let docTab = dyn(0xF2E1AC, 0x3A2F12)
    static let docTabOn = dyn(0xFBEFC7, 0x4A3C14)
    static let docText = dyn(0x6B4E00, 0xF3D98B)
    static let docTextOn = dyn(0x3D2C00, 0xFFF3CC)
    static let bar = dyn(0xF7F7F9, 0x2B2B33)
    static let url = dyn(0xFFFFFF, 0x16161B)
    static let urlLine = dyn(0xD2D1CB, 0x16161B)
    static let btn = dyn(0xE4E4E9, 0x3A3A43)
    static let btnHover = dyn(0xD8D8DE, 0x46464F)
    static let kbd = dyn(0xD0D0D7, 0x2A2A31)
    static let kbdText = dyn(0x55555F, 0xB8B8C4)
    static let accent = Color(nsColor: rgb(0x4C7DFF))
    static let accentKbd = Color(nsColor: rgb(0x3A63D8))
    static let line = dyn(0xD6D6DC, 0x34343C)
    static let rail = dyn(0xEFEFF2, 0x141418)
    static let secure = dyn(0x1E7A4C, 0x4CC38A)
    // The sticky note: always yellow paper.
    static let paper = Color(nsColor: rgb(0xF7E27A))
    static let paperTop = Color(nsColor: rgb(0xEED35A))
    static let paperHead = Color(nsColor: rgb(0x5D5112))
    static let paperInk = Color(nsColor: rgb(0x2B2608))
    static let paperMine = Color(nsColor: rgb(0x1D2A66))
    static let paperLine = Color(nsColor: rgb(0xC9B247))
    static let paperLabel = Color(nsColor: rgb(0x6B5D14))
}

/// A shape with round top corners only (a tab).
private struct TopRounded: Shape {
    var r: CGFloat
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r), control: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

// MARK: - The browser: tabs, toolbar, page

struct BrowserPaneView: View {
    @ObservedObject var browser: SessionBrowser
    /// In the window of its own: "Back into the session" instead of Bigger and Pop out.
    var popped = false

    var body: some View {
        HStack(spacing: 0) {
            NoteColumn(browser: browser)
            VStack(spacing: 0) {
                BrowserTabRow(browser: browser)
                if let page = browser.front {
                    BrowserToolbar(browser: browser, page: page, popped: popped)
                    PageStrips(page: page)
                }
                BrowserPageHolderView(browser: browser)
            }
        }
        .background(BP.bar)
    }
}

/// The note's column on the left of the page: the note at its top. Folded: a thin strip with
/// the note's top bar on its side (+ unfolds it, ✕ hides it).
private struct NoteColumn: View {
    @ObservedObject var browser: SessionBrowser

    var body: some View {
        if browser.noteShown && browser.noteDocked {
            Group {
                if browser.noteFolded {
                    VStack(spacing: 8) {
                        Button { browser.noteFolded = false } label: {
                            Image(systemName: "plus").font(.system(size: 10, weight: .bold)).frame(width: 22, height: 22).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Unfold the note")
                        .accessibilityLabel("Unfold the note")
                        Button { browser.noteShown = false } label: {
                            Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).frame(width: 22, height: 22).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Hide the note (⌘J shows it again)")
                        .accessibilityLabel("Hide the note")
                        let label = "Note · " + browser.sessionName
                        let w = ceil((label as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width) + 4
                        Text(label).font(.system(size: 12)).lineLimit(1).fixedSize()
                            .frame(width: w, height: 16).rotationEffect(.degrees(-90)).frame(width: 16, height: w)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(BP.paperHead)
                    .padding(.top, 8)
                    .frame(width: SessionBrowser.foldedColumn - 8)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .background(RoundedRectangle(cornerRadius: 6).fill(BP.paperTop))
                    .padding(4)
                    .clipped()
                } else {
                    NoteDockHolderView(browser: browser)
                }
            }
            .frame(width: browser.noteColumnWidth)
            .frame(maxHeight: .infinity)
            .background(BP.strip)
            .overlay(alignment: .trailing) { Rectangle().fill(BP.line).frame(width: 1) }
        }
    }
}

/// Holds the note of the column in one window (like the page, it moves into the window in front).
private struct NoteDockHolderView: NSViewRepresentable {
    let browser: SessionBrowser
    func makeNSView(context: Context) -> NoteDockHolder { NoteDockHolder(browser: browser) }
    func updateNSView(_ v: NoteDockHolder, context: Context) { v.browser = browser; v.adoptIfFront() }
}

final class NoteDockHolder: NSView {
    var browser: SessionBrowser
    private var keyObserver: Any?
    private var sub: AnyCancellable?

    override var isFlipped: Bool { true }

    init(browser: SessionBrowser) {
        self.browser = browser
        super.init(frame: .zero)
        sub = browser.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.adoptIfFront(); self?.needsLayout = true } }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        keyObserver = nil
        guard let window else {
            // This place left its window (Bigger, Smaller, another tab): the place that shows the
            // browser now takes the page and the note. Without this, they stayed in the place
            // that left, and the new place was empty.
            let b = browser
            DispatchQueue.main.async { MainActor.assumeIsolated { b.objectWillChange.send() } }
            return
        }
        keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.adopt() }
        }
        adoptIfFront()
        // The place it replaces may leave its window only after this one joined.
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.adoptIfFront() } }
    }

    @MainActor func adoptIfFront() {
        guard let window, browser.popped == (window === browser.popWindow) else { return }
        let v = browser.dockView
        if window.isKeyWindow || v.superview == nil || v.window == nil || v.superview === self { adopt() }
    }

    @MainActor func adopt() {
        guard let window, browser.popped == (window === browser.popWindow) else { return }
        let v = browser.dockView
        if v.superview !== self { v.removeFromSuperview(); addSubview(v) }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let v = browser.dockView
        guard v.superview === self else { return }
        let h = min(v.fittingSize.height, max(40, bounds.height - 16))
        v.frame = NSRect(x: 8, y: 8, width: 280, height: h).integral
    }

    deinit {
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
    }
}

/// The tab row: web pages on the left with +, Docs on the right.
private struct BrowserTabRow: View {
    @ObservedObject var browser: SessionBrowser

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(browser.tabs.filter { !$0.isDoc }, id: \.self) { BrowserTab(browser: browser, page: $0) }
            Button { browser.newTab() } label: {
                Image(systemName: "plus").font(.system(size: 14, weight: .medium))
                    .frame(width: 30, height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(BP.tabText)
            .help("New tab (⌘T)")
            .accessibilityLabel("New tab")
            Spacer(minLength: 12)
            ForEach(browser.tabs.filter { $0.isDoc }, id: \.self) { BrowserTab(browser: browser, page: $0) }
        }
        .padding(.horizontal, 8)
        .frame(height: 40, alignment: .bottom)
        .frame(maxWidth: .infinity)
        .background(BP.strip)
        .overlay(alignment: .bottom) { Rectangle().fill(BP.line).frame(height: 1) }
    }
}

private struct BrowserTab: View {
    @ObservedObject var browser: SessionBrowser
    @ObservedObject var page: DocPage
    @State private var hover = false

    var body: some View {
        let on = browser.front === page
        HStack(spacing: 7) {
            icon
            Text(page.name)
                .font(.system(size: 12.5, weight: on ? .semibold : .regular))
                .lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 2)
            Button { browser.close(page) } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                    .frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(on || hover ? 1 : 0.7)
            .help(on ? "Close this tab (⌘W)" : "Close this tab")
            .accessibilityLabel("Close \(page.name)")
        }
        .padding(.leading, 10).padding(.trailing, 6)
        .foregroundStyle(page.isDoc ? (on ? BP.docTextOn : BP.docText) : (on ? BP.tabTextOn : BP.tabText))
        .frame(minWidth: 72, idealWidth: page.isDoc ? 190 : 200, maxWidth: page.isDoc ? 190 : 200, minHeight: 32, maxHeight: 32)
        .background(TopRounded(r: 9).fill(page.isDoc ? (on ? BP.docTabOn : BP.docTab) : (on ? BP.tabOn : BP.tab)).opacity(hover && !on ? 0.85 : 1))
        .contentShape(Rectangle())
        .onTapGesture { browser.select(page) }
        .onHover { hover = $0 }
        .help(page.url?.absoluteString ?? page.name)
        .accessibilityElement(children: .contain)
        .accessibilityLabel((page.isDoc ? "Doc: " : "Tab: ") + page.name + (on ? ", in front" : ""))
        .contextMenu {
            Button("Open in browser") { if let u = page.url { SessionsLinkOpener.open(u, nextToSession: false) } }
            Button("Copy link") {
                guard let u = page.url else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(u.absoluteString, forType: .string)
            }
            Divider()
            Button("Close other tabs") { browser.closeOthers(page) }.disabled(browser.tabs.count < 2)
            Button("Close tab") { browser.close(page) }
        }
    }

    /// A Doc: the page sign (▤), so a Doc tab differs by shape as well as by color. A web page:
    /// its site icon, else the first letter of its site.
    @ViewBuilder private var icon: some View {
        if page.isDoc {
            Text("▤").font(.system(size: 13, weight: .bold)).frame(width: 14, height: 14)
        } else if let img = page.favicon {
            Image(nsImage: img).resizable().interpolation(.high).frame(width: 14, height: 14)
                .clipShape(RoundedRectangle(cornerRadius: 3))
        } else if page.loading {
            ProgressView().controlSize(.mini).frame(width: 14, height: 14)
        } else {
            Text(letter).font(.system(size: 9, weight: .heavy)).foregroundColor(.white)
                .frame(width: 14, height: 14)
                .background(RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: .systemGray)))
        }
    }

    private var letter: String {
        var h = page.url?.host ?? ""
        if h.hasPrefix("www.") { h.removeFirst(4) }
        return h.first.map { String($0).uppercased() } ?? "•"
    }
}

/// Back, forward, reload, the address, then Note, Bigger and Pop out (or Back into the session).
private struct BrowserToolbar: View {
    @ObservedObject var browser: SessionBrowser
    @ObservedObject var page: DocPage
    let popped: Bool

    /// How the buttons on the right show: with their word and key; as a sign and key; as a sign.
    enum Fit { case full, keys, signs }

    /// One button on the right: its sign, its word, its key.
    private struct Pill {
        let symbol: String, word: String, key: String?, help: String, primary: Bool
        let action: () -> Void
    }

    private var pills: [Pill] {
        var out = [Pill(symbol: "pencil", word: "Note", key: "⌘J", help: "Note: show the sticky note, with the keyboard in it (⌘J)", primary: false) { browser.toggleNote() }]
        if popped {
            out.append(Pill(symbol: "arrow.down.to.line", word: "Back into the session", key: nil,
                            help: "Back into the session: put the browser back next to the terminal", primary: false) { browser.popIn() })
        } else {
            out.append(Pill(symbol: browser.big ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                            word: browser.big ? "Smaller" : "Bigger", key: "⌘\\",
                            help: browser.big ? "Smaller: show the terminal again (⌘\\)" : "Bigger: give the page most of the window (⌘\\)",
                            primary: browser.big) { browser.setBig(!browser.big) })
            out.append(Pill(symbol: "macwindow.on.rectangle", word: "Pop out", key: nil,
                            help: "Pop out: move the browser into a window of its own", primary: false) { browser.popOut() })
        }
        return out
    }

    /// The address keeps at least 45% of the toolbar: when the buttons with their words do not
    /// leave it that, they show as a sign and their key, then as a sign only (each says its
    /// word and key in its tooltip).
    private func fit(_ width: CGFloat) -> Fit {
        let fixed: CGFloat = 20 + 3 * 30 + 4 * 6   // the edges, back, forward, reload, the gaps
        for f in [Fit.full, .keys] {
            let buttons = pills.reduce(CGFloat(0)) { $0 + Self.width($1, f) + 6 }
            if width - fixed - buttons >= width * 0.45 { return f }
        }
        return .signs
    }

    private static let wordFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    private static let keyFont = NSFont.systemFont(ofSize: 11, weight: .medium)

    private static func width(_ p: Pill, _ f: Fit) -> CGFloat {
        let pad: CGFloat = f == .full ? 20 : 14, sign: CGFloat = 13
        var w = pad + sign
        if f == .full { w += 6 + ceil((p.word as NSString).size(withAttributes: [.font: wordFont]).width) }
        if f != .signs, let k = p.key { w += (f == .full ? 6 : 4) + 8 + ceil((k as NSString).size(withAttributes: [.font: keyFont]).width) }
        return w
    }

    var body: some View {
        GeometryReader { g in
            let f = fit(g.size.width)
            HStack(spacing: 6) {
                icon("chevron.left", "Back") { page.webView.goBack() }.disabled(!page.canGoBack)
                icon("chevron.right", "Forward") { page.webView.goForward() }.disabled(!page.canGoForward)
                icon(page.loading ? "xmark" : "arrow.clockwise", page.loading ? "Stop loading" : "Reload this page") {
                    if page.loading { page.webView.stopLoading() } else if page.webView.url == nil { page.loadIfPending() } else { page.webView.reload() }
                }
                AddressBox(browser: browser, page: page)
                    .frame(minWidth: g.size.width * 0.45)
                ForEach(pills.indices, id: \.self) { i in pill(pills[i], f) }
            }
            .padding(.horizontal, 10)
            .frame(width: g.size.width, height: 42)
        }
        .frame(height: 42)
        .background(BP.bar)
        .overlay(alignment: .bottom) { Rectangle().fill(BP.line).frame(height: 1) }
    }

    private func icon(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 14, weight: .semibold))
                .frame(width: 30, height: 30).contentShape(Rectangle())
        }
        .buttonStyle(IconButtonStyle())
        .help(help)
        .accessibilityLabel(help)
    }

    private func pill(_ p: Pill, _ f: Fit) -> some View {
        Button(action: p.action) {
            HStack(spacing: f == .full ? 6 : 4) {
                Image(systemName: p.symbol).font(.system(size: 11.5, weight: .bold))
                if f == .full { Text(p.word).font(.system(size: 12.5, weight: .semibold)).lineLimit(1) }
                if f != .signs, let key = p.key {
                    Text(key).font(.system(size: 11, weight: .medium))
                        .foregroundStyle(p.primary ? Color(nsColor: rgb(0xE6EDFF)) : BP.kbdText)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 4).fill(p.primary ? BP.accentKbd : BP.kbd))
                }
            }
            .padding(.horizontal, f == .full ? 10 : 7)
            .frame(height: 30)
            .fixedSize()
            .contentShape(Rectangle())
        }
        .buttonStyle(PillButtonStyle(primary: p.primary))
        .help(p.help)
        .accessibilityLabel(p.word)
    }
}

private struct IconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration) }
    private struct Styled: View {
        let configuration: ButtonStyle.Configuration
        @Environment(\.isEnabled) private var enabled
        @State private var hover = false
        var body: some View {
            configuration.label
                .foregroundStyle(BP.tabText)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(configuration.isPressed ? 0.16 : hover ? 0.09 : 0)))
                .opacity(enabled ? 1 : 0.35)
                .onHover { hover = $0 }
        }
    }
}

private struct PillButtonStyle: ButtonStyle {
    let primary: Bool
    func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration, primary: primary) }
    private struct Styled: View {
        let configuration: ButtonStyle.Configuration
        let primary: Bool
        @State private var hover = false
        var body: some View {
            configuration.label
                .foregroundStyle(primary ? Color.white : Color.primary)
                .background(RoundedRectangle(cornerRadius: 8).fill(primary ? BP.accent : (hover ? BP.btnHover : BP.btn)))
                .opacity(configuration.isPressed ? 0.8 : 1)
                .onHover { hover = $0 }
        }
    }
}

/// The address: a lock for a secure page (a globe for one that is not), then the field.
private struct AddressBox: View {
    let browser: SessionBrowser
    @ObservedObject var page: DocPage

    var body: some View {
        let scheme = page.url?.scheme?.lowercased() ?? ""
        let blank = page.url == nil || page.url?.absoluteString == "about:blank"
        HStack(spacing: 7) {
            Image(systemName: blank ? "magnifyingglass" : scheme == "https" ? "lock.fill" : "globe")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(scheme == "https" ? BP.secure : BP.tabText)
                .accessibilityLabel(blank ? "Search" : scheme == "https" ? "Secure page" : "Not a secure page")
            AddressField(browser: browser, url: page.url)
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 8).fill(BP.url))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(BP.urlLine))
    }
}

/// The address field: the site in full color and the rest lighter while you read it; the
/// whole address, selected, while you type. ↩ goes there (or searches), esc goes back to the
/// terminal.
private struct AddressField: NSViewRepresentable {
    let browser: SessionBrowser
    let url: URL?

    func makeCoordinator() -> Coordinator { Coordinator(browser: browser) }

    func makeNSView(context: Context) -> AddressTextField {
        let f = AddressTextField()
        f.isBordered = false
        f.isBezeled = false
        f.drawsBackground = false
        f.focusRingType = .none
        f.font = .systemFont(ofSize: 13)
        f.usesSingleLineMode = true
        f.cell?.isScrollable = true
        f.cell?.wraps = false
        f.lineBreakMode = .byTruncatingTail
        f.placeholderString = "Search Google or type a web address"
        f.setContentHuggingPriority(.defaultLow, for: .horizontal)
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        f.delegate = context.coordinator
        f.setAccessibilityLabel("Address")
        browser.addressFields.add(f)
        f.show(url)
        return f
    }

    func updateNSView(_ f: AddressTextField, context: Context) {
        context.coordinator.browser = browser
        browser.addressFields.add(f)
        f.show(url)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var browser: SessionBrowser
        init(browser: SessionBrowser) { self.browser = browser }

        func controlTextDidEndEditing(_ note: Notification) {
            guard let f = note.object as? AddressTextField else { return }
            MainActor.assumeIsolated { f.show(f.shownURL) }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            MainActor.assumeIsolated {
                switch selector {
                case #selector(NSResponder.insertNewline(_:)):
                    browser.go(control.stringValue)
                    return true
                case #selector(NSResponder.cancelOperation(_:)):
                    (control as? AddressTextField).map { $0.show($0.shownURL) }
                    browser.focusTerminal()
                    return true
                default: return false
                }
            }
        }
    }
}

final class AddressTextField: NSTextField {
    private(set) var shownURL: URL?
    private var editing: Bool { currentEditor() != nil }

    func show(_ url: URL?) {
        shownURL = url
        guard !editing else { return }
        attributedStringValue = Self.pretty(url)
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            stringValue = Self.plain(shownURL)
            currentEditor()?.selectAll(nil)
        }
        return ok
    }

    static func plain(_ u: URL?) -> String {
        guard let u, u.absoluteString != "about:blank" else { return "" }
        return u.absoluteString
    }

    /// "us.simplero.6.test/admin/products": the site in full color, the rest lighter.
    static func pretty(_ u: URL?) -> NSAttributedString {
        let out = NSMutableAttributedString()
        guard let u, u.absoluteString != "about:blank" else { return out }
        let font = NSFont.systemFont(ofSize: 13)
        let host = u.host ?? ""
        guard !host.isEmpty, let r = u.absoluteString.range(of: host) else {
            return NSAttributedString(string: u.absoluteString, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        }
        let scheme = u.scheme?.lowercased() == "https" ? "" : String(u.absoluteString[..<r.lowerBound])
        let rest = String(u.absoluteString[r.upperBound...])
        out.append(NSAttributedString(string: scheme, attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
        out.append(NSAttributedString(string: host, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.labelColor]))
        out.append(NSAttributedString(string: rest == "/" ? "" : rest, attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
        return out
    }
}

/// Under the toolbar: the find bar (⌘F), and a strip when Simplero needs a sign-in.
private struct PageStrips: View {
    @ObservedObject var page: DocPage

    var body: some View {
        if page.finding {
            FindBar(page: page)
            Divider()
        }
        if page.needsPhoneLink {
            HStack(spacing: 8) {
                Image(systemName: "key").font(.system(size: 11))
                Text("Sign in once with Phone Link, and pages here sign in by themselves.")
                    .font(.system(size: 12)).lineLimit(2)
                Spacer(minLength: 4)
                Button("Phone Link…") { PhoneLinkWindow.show() }.controlSize(.small)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.accentColor.opacity(0.12))
            Divider()
        }
    }
}

// MARK: - The page and its note

/// Holds the page in front and the note over it, in one window. A session's tabs are separate
/// windows (and the browser can pop out), so the page moves into the one in front.
private struct BrowserPageHolderView: NSViewRepresentable {
    let browser: SessionBrowser
    func makeNSView(context: Context) -> BrowserPageHolder { BrowserPageHolder(browser: browser) }
    func updateNSView(_ v: BrowserPageHolder, context: Context) { v.browser = browser; v.adoptIfFront() }
}

final class BrowserPageHolder: NSView {
    var browser: SessionBrowser { didSet { if browser !== oldValue { watch() } } }
    private var keyObserver: Any?
    private var sub: AnyCancellable?

    override var isFlipped: Bool { true }

    init(browser: SessionBrowser) {
        self.browser = browser
        super.init(frame: .zero)
        watch()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func watch() {
        browser.pageHolders.add(self)
        sub = browser.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.adoptIfFront(); self?.needsLayout = true } }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        keyObserver = nil
        guard let window else {
            // This place left its window (Bigger, Smaller, another tab): the place that shows the
            // browser now takes the page and the note. Without this, they stayed in the place
            // that left, and the new place was empty.
            let b = browser
            DispatchQueue.main.async { MainActor.assumeIsolated { b.objectWillChange.send() } }
            return
        }
        keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.adopt() }
        }
        adoptIfFront()
        // The place it replaces may leave its window only after this one joined.
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.adoptIfFront() } }
    }

    @MainActor func adoptIfFront() {
        guard let window, browser.popped == (window === browser.popWindow) else { return }
        guard let web = browser.front?.webView else { adopt(); return }
        if window.isKeyWindow || web.superview == nil || web.window == nil || web.superview === self { adopt() }
    }

    @MainActor func adopt() {
        guard let window, browser.popped == (window === browser.popWindow) else { return }
        let note = browser.noteView
        guard let web = browser.front?.webView else {
            for v in subviews { v.removeFromSuperview() }
            return
        }
        // Another tab's page leaves.
        for v in subviews where v !== web && v !== note { v.removeFromSuperview() }
        if web.superview !== self {
            web.removeFromSuperview()
            web.frame = bounds
            web.autoresizingMask = [.width, .height]
            addSubview(web, positioned: .below, relativeTo: nil)
        }
        if browser.noteShown && !browser.noteDocked {
            if note.superview !== self {
                note.removeFromSuperview()
                addSubview(note, positioned: .above, relativeTo: web)
            }
        } else if note.superview === self {
            note.removeFromSuperview()
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        if let web = browser.front?.webView, web.superview === self { web.frame = bounds }
        placeNote()
    }

    /// The note at its place from the top right corner, always inside the page.
    private func placeNote() {
        let note = browser.noteView
        guard note.superview === self else { return }
        let size = note.fittingSize
        let w = min(size.width, max(120, bounds.width - 16)), h = min(size.height, max(40, bounds.height - 16))
        let x = max(8, min(bounds.width - browser.notePos.x - w, bounds.width - w - 8))
        let y = max(8, min(browser.notePos.y, bounds.height - h - 8))
        note.frame = NSRect(x: x, y: y, width: w, height: h).integral
        // Keep the place it shows at (after a drag past the edge, or a smaller window).
        if !browser.draggingNote, bounds.width > 200, bounds.height > 100 {
            let held = CGPoint(x: bounds.width - x - w, y: y)
            if abs(held.x - browser.notePos.x) > 1 || abs(held.y - browser.notePos.y) > 1 { browser.notePos = held }
        }
    }

    deinit {
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
    }
}

/// The sticky note: the session's text, then yours. Drag it by its top bar; – folds it,
/// ✕ hides it (⌘J shows it again).
struct StickyNoteView: View {
    @ObservedObject var browser: SessionBrowser
    /// In its column (a drag moves it onto the page), or over the page (a drag moves it there).
    let docked: Bool
    @State private var dragStart: CGPoint?

    var body: some View {
        VStack(spacing: 0) {
            header
            if !browser.noteFolded {
                VStack(alignment: .leading, spacing: 0) {
                    NoteEditor(text: $browser.noteAgent, placeholder: "No note from the session yet.", color: BP.paperInk, maxLines: 16)
                        .accessibilityLabel("The session's note")
                    Rectangle()
                        .stroke(style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        .foregroundStyle(BP.paperLine)
                        .frame(height: 1)
                        .padding(.horizontal, 5)
                        .padding(.top, 8)
                    Text("You")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(BP.paperLabel)
                        .padding(.leading, 5).padding(.top, 7).padding(.bottom, 1)
                    NoteEditor(text: $browser.noteYou, placeholder: "Your notes for the session…", color: BP.paperMine, maxLines: 10)
                        .accessibilityLabel("Your note")
                }
                .padding(.horizontal, 9)
                .padding(.top, 9)
                .padding(.bottom, 11)
            }
        }
        .frame(width: 280)
        .background(BP.paper)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(BP.paperLine.opacity(docked ? 0.6 : 0)))
        .environment(\.colorScheme, .light)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("⋮⋮").font(.system(size: 12, weight: .heavy)).tracking(-2).accessibilityHidden(true)
            TimelineView(.periodic(from: .now, by: 30)) { _ in
                Text(title).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 4)
            Button { browser.noteFolded.toggle() } label: {
                Image(systemName: browser.noteFolded ? "plus" : "minus").font(.system(size: 10, weight: .bold))
                    .frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(browser.noteFolded ? "Unfold the note" : "Fold the note")
            .accessibilityLabel(browser.noteFolded ? "Unfold the note" : "Fold the note")
            Button { browser.noteShown = false; browser.focusPage() } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                    .frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Hide the note (⌘J shows it again)")
            .accessibilityLabel("Hide the note")
        }
        .font(.system(size: 12))
        .foregroundStyle(BP.paperHead)
        .padding(.leading, 10).padding(.trailing, 6)
        .frame(height: 30)
        .background(BP.paperTop)
        .contentShape(Rectangle())
        .onHover { inside in if inside { NSCursor.openHand.push() } else { NSCursor.pop() } }
        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { v in
                if docked { NSCursor.closedHand.set(); return }   // it lands where you drop it
                if dragStart == nil { dragStart = browser.notePos; browser.draggingNote = true }
                let s = dragStart ?? browser.notePos
                // The place is held from the top right corner: right is a smaller x.
                browser.notePos = CGPoint(x: s.x - v.translation.width, y: s.y + v.translation.height)
            }
            .onEnded { v in
                dragStart = nil
                browser.draggingNote = false
                if docked {
                    // Dropped on the page: it stays there. Dropped near its column: nothing changes.
                    if abs(v.translation.width) > 40 || abs(v.translation.height) > 40 {
                        browser.dropNote(atScreen: NSEvent.mouseLocation, grab: CGPoint(x: 40, y: 15))
                    }
                } else {
                    // Past the page's left edge: back into its column. Else it stays where it is.
                    browser.dropNote(atScreen: NSEvent.mouseLocation, grab: nil)
                    if !browser.noteDocked { browser.notePos = browser.notePos }   // the page holds it inside again
                }
                browser.changed()
            })
    }

    /// "ui-upgrades · 2 min ago": the session, and when it wrote its note.
    private var title: String {
        guard browser.noteAt > 0 else { return browser.sessionName }
        let d = max(0, Date().timeIntervalSince1970 - browser.noteAt)
        let ago = d < 60 ? "just now" : d < 3600 ? "\(Int(d / 60)) min ago" : d < 86400 ? "\(Int(d / 3600)) h ago" : "\(Int(d / 86400)) d ago"
        return "\(browser.sessionName) · \(ago)"
    }
}

/// A text you can edit that is as tall as its text (up to `maxLines`; then it scrolls).
private struct NoteEditor: View {
    @Binding var text: String
    let placeholder: String
    let color: Color
    let maxLines: Int
    private let font = Font.system(size: 14)

    var body: some View {
        // The hidden text sets the height; the editor lies over it.
        Text(text.isEmpty ? " " : text + " ")
            .font(font)
            .lineLimit(maxLines)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 5)
            .opacity(0)
            .accessibilityHidden(true)
            .overlay(alignment: .topLeading) {
                TextEditor(text: $text)
                    .font(font)
                    .foregroundColor(color)
                    .scrollContentBackground(.hidden)
                    .scrollIndicators(.never)
                    .background(Color.clear)
            }
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder).font(font).foregroundStyle(color.opacity(0.45))
                        .padding(.leading, 5).allowsHitTesting(false)
                }
            }
    }
}

// MARK: - Bigger: the rail and the browser

/// Bigger: the terminal folds into a thin rail with the session's state; the browser takes
/// the rest. A click on the rail (or ⌘\) brings the terminal back.
struct BigBrowserView: View {
    @ObservedObject var browser: SessionBrowser

    var body: some View {
        HStack(spacing: 0) {
            BrowserRail(browser: browser)
            Rectangle().fill(BP.line).frame(width: 1)
            BrowserPaneView(browser: browser)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct BrowserRail: View {
    @ObservedObject var browser: SessionBrowser
    @ObservedObject private var store = SessionsStore.shared

    var body: some View {
        let s = browser.sessionItem(store.payload)
        let look = Self.look(s)
        let label = "\(s?.n ?? browser.sessionName) · \(look.word)" + (s?.la.map { " · " + Self.ago($0, now: store.now) } ?? "")
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let w = ceil((label as NSString).size(withAttributes: [.font: font]).width) + 4
        VStack(spacing: 12) {
            Group {
                if look.spin {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: look.symbol).font(.system(size: 17, weight: .semibold)).foregroundStyle(look.color)
                }
            }
            .frame(width: 24, height: 24)
            Text(label)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .frame(width: w, height: 16)
                .rotationEffect(.degrees(-90))
                .frame(width: 16, height: w)
            Spacer(minLength: 0)
        }
        .padding(.top, 14)
        .frame(width: 64)
        .frame(maxHeight: .infinity, alignment: .top)
        .clipped()
        .background(BP.rail)
        .contentShape(Rectangle())
        .onTapGesture { browser.setBig(false) }
        .help("Show the terminal again (⌘\\)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label + ". Click to show the terminal again.")
        .accessibilityAddTraits(.isButton)
    }

    /// The session's state as the panel says it: a sign and a word (never only a color).
    private static func look(_ s: SessionItem?) -> (symbol: String, word: String, color: Color, spin: Bool) {
        let needs: Set<String> = ["permission", "question", "review", "heads_up"]
        let st = (s?.u == true && needs.contains(s?.st ?? "")) ? "urgent" : (s?.st ?? "info")
        switch st {
        case "working": return ("circle.dotted", "Working", .accentColor, true)
        case "urgent": return ("exclamationmark.triangle.fill", "Urgent", .orange, false)
        case "permission": return ("hand.raised.fill", "Approve", .orange, false)
        case "question": return ("questionmark.circle.fill", "Answer", .orange, false)
        case "review": return ("eye.fill", "Look at it", .orange, false)
        case "heads_up": return ("exclamationmark.triangle.fill", "Read this", .orange, false)
        case "reading": return ("ellipsis.circle", "Reading", .secondary, false)
        case "done": return ("checkmark.circle.fill", "Done", .green, false)
        case "handled": return ("checkmark.circle.fill", "Handled", .green, false)
        case "shell": return ("terminal", "Terminal", .secondary, false)
        default: return ("checkmark.circle", "Answered", .secondary, false)
        }
    }

    /// "now", "5m", "1h 31m", "3d".
    private static func ago(_ t: Int, now: Int) -> String {
        let d = max(0, now - t)
        if d < 60 { return "now" }
        if d < 3600 { return "\(d / 60)m" }
        if d < 86400 { return "\(d / 3600)h \((d % 3600) / 60)m" }
        return "\(d / 86400)d"
    }
}
