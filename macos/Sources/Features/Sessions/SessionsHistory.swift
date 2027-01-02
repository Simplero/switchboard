import AppKit

/// Back and forward between sessions, like a browser: ⌘[ and ⌘], the mouse's back and forward
/// buttons, the ‹ › buttons in the title bar and in the sidebar. History (the clock button) and
/// the title bar buttons' menus list the sessions behind and ahead of the one in front, and jump
/// to any of them.
///
/// - A session counts as a visit when you stayed on it for at least a second, or typed in it
///   (stepping through the list with ⌘↓ does not fill the history; a quick answer does count).
/// - Each session is in the history once, at its latest place. Back goes strictly by time: the
///   session you left last comes first. The sidebar's Visited sort uses the same times.
/// - A new visit after you went back keeps the sessions ahead of you: they go behind you, in the
///   order you saw them (a browser drops them; here they would be gone from History too).
/// - Back and forward skip sessions that are no longer running; History shows them as closed,
///   and clicking one reopens it.
@MainActor
final class SessionHistory {
    static let shared = SessionHistory()

    /// Posted when what back and forward go to changes (the title bar buttons listen).
    static let changedNote = Notification.Name("SessionHistory.changed")

    private(set) var back: [String] = []
    private(set) var forward: [String] = []
    private(set) var current: String?
    private var currentSince = Date()
    /// You typed in the session in front: it counts as a visit, also when you leave within a second.
    private var currentUsed = false
    /// The session a back, forward or History jump is going to (its arrival is not a new visit).
    private var arriving: String?
    /// The history before that jump: when another session comes to the front first, the jump did
    /// not land, and the history goes back to this.
    private var beforeJump: (back: [String], forward: [String], current: String?, since: Date, used: Bool)?

    /// When you last visited each session (left it after a visit), seconds since 1970. The
    /// session in front is "now". The order of `back` is the order of these times.
    private(set) var visitedAt: [String: Double] = [:]
    /// While Switchboard brings its sessions back after a restart, tabs come to the front on
    /// their own: those are not visits.
    private(set) var restoring = false

    static let limit = 50
    /// How long you stay on a session for it to count as a visit (checks set a longer one).
    static var minStay: TimeInterval = 1
    private static let defaultsKey = "sessions.history"

    init() {
        let d = UserDefaults.standard.dictionary(forKey: Self.defaultsKey) ?? [:]
        back = d["back"] as? [String] ?? []
        forward = d["forward"] as? [String] ?? []
        current = (d["current"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        // The session in front before a restart was a visit: it keeps its place when you leave it.
        currentUsed = current != nil
        if let v = d["visitedAt"] as? [String: Double] {
            visitedAt = v
        } else {
            // The first run of this: the times the sidebar kept of when you looked at each session.
            visitedAt = (UserDefaults.standard.dictionary(forKey: "sessions.visits") as? [String: Double]) ?? [:]
        }
    }

    /// The session in front changed (SessionsStore.refreshFocus). `at`: when it came to the front
    /// (its row can come some seconds after its terminal).
    func visited(_ key: String, at: Date = Date()) {
        guard !restoring else { return }
        if let a = arriving {
            arriving = nil
            let before = beforeJump
            beforeJump = nil
            if a == key {
                // The jump landed.
                if current != key { current = key; currentSince = at }
                changed()
                return
            }
            // Another session came to the front before the jump landed (the session was gone,
            // or you went somewhere else first): the jump did not happen.
            if let b = before {
                back = b.back; forward = b.forward; current = b.current; currentSince = b.since; currentUsed = b.used
            }
        }
        guard key != current else { return }
        // The sessions ahead of you (you went back from them) stay: behind you, in the order
        // you saw them.
        var behind = back + forward.filter { !back.contains($0) && visitedAt[$0] != nil }
        forward.removeAll()
        // The session you leave is a visit now if you stayed on it or typed in it. Passing
        // through on the way to another does not count, and does not drop its earlier visit
        // either (also when back or forward took you there).
        if let c = current {
            let counted = currentUsed || at.timeIntervalSince(currentSince) >= Self.minStay
            if counted { visitedAt[c] = at.timeIntervalSince1970 }
            if counted || visitedAt[c] != nil {
                behind.removeAll { $0 == c }
                behind.append(c)
            }
        }
        // Strictly by time: the session you left last is the first one back.
        behind = behind.enumerated().sorted {
            let a = visitedAt[$0.element] ?? 0, b = visitedAt[$1.element] ?? 0
            return a != b ? a < b : $0.offset < $1.offset
        }.map(\.element)
        if behind.count > Self.limit { behind.removeFirst(behind.count - Self.limit) }
        back = behind
        current = key
        currentSince = at
        currentUsed = false
        changed()
    }

    /// A restart brings the sessions back: no visits until it is done.
    func beginRestore() { restoring = true }

    /// The sessions are back: show the session you were on before the restart (the tab AppKit
    /// put in front is any one of them), and count visits again from now.
    func endRestore() {
        guard restoring else { return }
        restoring = false
        arriving = nil
        beforeJump = nil
        currentSince = Date()
        SessionsStore.shared.forgetHistoryFront()
        if let c = current, isOpen(c), SessionsStore.shared.historyFrontKey != c {
            SessionsStore.shared.open(key: c, via: "the session you were on before the restart")
        }
        announce()
    }

    /// For checks: an empty history, with the session in front as current.
    func resetForCheck(current k: String?) {
        back = []; forward = []; current = k; currentSince = Date(); currentUsed = false
        arriving = nil; beforeJump = nil; visitedAt = [:]
        changed()
    }

    /// You typed in the session in front (SessionsStore's key monitor).
    func used() {
        guard !currentUsed, current != nil else { return }
        currentUsed = true
    }
    var currentIsUsed: Bool { currentUsed }

    var canGoBack: Bool { backTarget != nil }
    var canGoForward: Bool { forwardTarget != nil }
    /// Where back and forward go: the nearest session that still runs.
    /// Demo mode (SBDemo): none, so no real session name shows on the buttons or in their menus.
    var backTarget: String? { SBDemo.active ? nil : back.last { $0 != current && isOpen($0) } }
    var forwardTarget: String? { SBDemo.active ? nil : forward.first(where: isOpen) }

    /// Demo mode turned on or off: the buttons show it.
    func demoChanged() { announced = ""; announce() }

    func goBack(_ via: String = "back") {
        guard !SBDemo.active, let i = back.lastIndex(where: { $0 != current && isOpen($0) }) else { return }
        jump(toBack: i, via: via)
    }

    func goForward(_ via: String = "forward") {
        guard !SBDemo.active, let i = forward.firstIndex(where: isOpen) else { return }
        jump(toForward: i, via: via)
    }

    /// Like a browser's history list: the sessions passed over move to the other side.
    func jump(toBack i: Int, via: String = "History") {
        guard back.indices.contains(i) else { return }
        let target = back[i]
        saveBeforeJump()
        noteLeaving()
        forward = Array(back[(i + 1)...]) + (current.map { [$0] } ?? []) + forward
        back = Array(back[..<i])
        arrive(target, via: via)
    }

    func jump(toForward i: Int, via: String = "History") {
        guard forward.indices.contains(i) else { return }
        let target = forward[i]
        saveBeforeJump()
        noteLeaving()
        back = back + (current.map { [$0] } ?? []) + Array(forward[..<i])
        forward = Array(forward[(i + 1)...])
        arrive(target, via: via)
    }

    /// You go back or forward from the session in front: if it was a visit, it was now.
    private func noteLeaving() {
        if let c = current, currentUsed || Date().timeIntervalSince(currentSince) >= Self.minStay {
            visitedAt[c] = Date().timeIntervalSince1970
        }
    }

    /// Several jumps before the first one lands: keep the history from before the first.
    private func saveBeforeJump() {
        if arriving == nil { beforeJump = (back, forward, current, currentSince, currentUsed) }
    }

    private func arrive(_ key: String, via: String) {
        // A session that stopped running drops out of what you step over (it stays in the
        // list as closed; History reopens it when you pick it).
        back.removeAll { $0 == key }
        forward.removeAll { $0 == key }
        current = key
        currentSince = Date()
        currentUsed = false
        // Already in front (the history had fallen behind): nothing to wait for.
        if SessionsStore.shared.historyFrontKey == key { arriving = nil; beforeJump = nil } else { arriving = key }
        changed()
        SessionsStore.shared.open(key: key, via: via)
    }

    /// A session's key changes when its conversation id arrives (a new session's first key →
    /// claude:<id>), or a pinned shell gets a new terminal: keep its place. The sidebar's data
    /// changed: say so when that changes what back and forward go to (a session closed or opened).
    func remap(_ rows: [SessionItem]) {
        var renamed: [String: String] = [:]
        // Only a key that is gone: a row keeps its "was" for good, and the old key can be a row
        // of its own again (a shell that came back after a restart next to the new one).
        let keys = Set(rows.map(\.k))
        for r in rows { if let was = r.was, was != r.k, !keys.contains(was) { renamed[was] = r.k } }
        func re(_ k: String) -> String { renamed[k] ?? k }
        let all = back + forward + [current, arriving, beforeJump?.current].compactMap { $0 } + (beforeJump.map { $0.back + $0.forward } ?? [])
        guard all.contains(where: { renamed[$0] != nil }) else { announce(); return }
        // Two keys can become one (a row that was there already takes the new terminal's place).
        var seen = Set<String>()
        back = back.map(re).reversed().filter { seen.insert($0).inserted }.reversed()
        forward = forward.map(re).filter { seen.insert($0).inserted }
        current = current.map(re); arriving = arriving.map(re)
        for (old, new) in renamed { if let t = visitedAt.removeValue(forKey: old) { visitedAt[new] = max(t, visitedAt[new] ?? 0) } }
        if let b = beforeJump { beforeJump = (b.back.map(re), b.forward.map(re), b.current.map(re), b.since, b.used) }
        changed()
    }

    private func isOpen(_ key: String) -> Bool {
        SessionsStore.shared.payload?.s.first(where: { $0.k == key })?.isOpen ?? false
    }

    private func changed() {
        // The visit times of the sessions you saw last (a long list of old ones is not needed).
        if visitedAt.count > 400 {
            let keep = visitedAt.sorted { $0.value > $1.value }.prefix(300)
            visitedAt = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        UserDefaults.standard.set(["back": back, "forward": forward, "current": current ?? "", "visitedAt": visitedAt] as [String: Any], forKey: Self.defaultsKey)
        announce()
    }

    /// The visit times as JSON, for the sidebar's Visited sort.
    var visitTimesJSON: String {
        let d = (try? JSONSerialization.data(withJSONObject: visitedAt.mapValues { Int($0) })) ?? Data("{}".utf8)
        return String(decoding: d, as: UTF8.self)
    }

    /// What the buttons show: on, and the name they go to. Sent only when it changes.
    private var announced = ""
    private func announce() {
        let b = backTarget, f = forwardTarget
        let sig = [b.map(name) ?? "", f.map(name) ?? "", "\(b != nil)", "\(f != nil)",
                   "\(back.count)", "\(forward.count)", current ?? ""].joined(separator: "\u{1}")
        guard sig != announced else { return }
        announced = sig
        SessionsWeb.shared.setHistory(back: b != nil, forward: f != nil)
        NotificationCenter.default.post(name: Self.changedNote, object: nil)
    }

    // MARK: Names and menus

    /// A session's name as History shows it: name, its login or agent, and "closed".
    func title(_ k: String) -> String? {
        guard let s = SessionsStore.shared.payload?.s.first(where: { $0.k == k }) else { return nil }
        var t = s.n
        if let lg = s.lg, !lg.isEmpty { t += "  ·  " + lg } else if s.a == "shell" { t += "  ·  shell" }
        if !s.isOpen { t += "  ·  closed" }
        return t
    }

    func name(_ k: String) -> String {
        SessionsStore.shared.payload?.s.first(where: { $0.k == k })?.n ?? "a session"
    }

    /// The sessions behind you (newest first) or ahead of you (nearest first), as the title bar
    /// buttons' menus list them: (title, closed, index in back or forward). Sessions that are gone
    /// from the sidebar are left out.
    func entries(back isBack: Bool, max: Int = 20) -> [(title: String, closed: Bool, index: Int)] {
        if SBDemo.active { return [] }
        let rows = SessionsStore.shared.payload?.s ?? []
        let list = isBack ? Array(back.enumerated().reversed()) : Array(forward.enumerated())
        var out: [(String, Bool, Int)] = []
        for (i, k) in list where k != current {
            guard let s = rows.first(where: { $0.k == k }), let t = title(k) else { continue }
            out.append((t, !s.isOpen, i))
            if out.count >= max { break }
        }
        return out
    }

    /// Forward (farthest at the top), the session in front (checked), then back, latest first.
    func menu(_ build: (String, Bool, @escaping () -> Void) -> NSMenuItem) -> NSMenu {
        let menu = NSMenu()
        func header(_ text: String) {
            let h = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            h.isEnabled = false
            menu.addItem(h)
        }
        let fwd = entries(back: false)
        if !fwd.isEmpty {
            header("Forward")
            for e in fwd.reversed() {
                menu.addItem(build(e.title, false) { SessionHistory.shared.jump(toForward: e.index, via: "the History menu") })
            }
            menu.addItem(.separator())
        }
        if !SBDemo.active, let c = current, let t = title(c) {
            let item = build(t, true) {}
            item.isEnabled = false
            menu.addItem(item)
        }
        let backs = entries(back: true)
        if !backs.isEmpty {
            menu.addItem(.separator())
            header("Back")
            for e in backs {
                menu.addItem(build(e.title, false) { SessionHistory.shared.jump(toBack: e.index, via: "the History menu") })
            }
        }
        if menu.items.isEmpty { header("No sessions visited yet") }
        return menu
    }
}

// MARK: - The ‹ › buttons in the title bar

/// ‹ or › in the title bar, next to “Switchboard bNNN”. A click goes back (forward) one step,
/// like ⌘[ (⌘]). Press and hold, right-click, or click the small ▾: a menu of the sessions behind
/// (ahead), and a click on one goes there. Dimmed and not clickable when there is nowhere to go.
@MainActor
final class SessionsHistoryButton: NSView {
    let isBack: Bool
    private(set) var isEnabled = false
    private var pressed = false { didSet { needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }
    private var observer: Any?
    /// The menu that is open now (for checks).
    private(set) var openMenu: NSMenu?

    static let width: CGFloat = 30
    static let height: CGFloat = 20
    /// Where the ▾ starts: a click right of it opens the menu.
    private static let arrowX: CGFloat = 18

    init(back: Bool) {
        isBack = back
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: Self.height))
        setAccessibilityRole(.menuButton)
        observer = NotificationCenter.default.addObserver(forName: SessionHistory.changedNote, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    override var intrinsicContentSize: NSSize { NSSize(width: Self.width, height: Self.height) }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The name of the session a click goes to, or nil.
    var targetName: String? {
        let h = SessionHistory.shared
        return (isBack ? h.backTarget : h.forwardTarget).map(h.name)
    }

    func refresh() {
        let target = targetName
        isEnabled = target != nil
        let key = isBack ? "⌘[" : "⌘]"
        if let target {
            toolTip = (isBack ? "Back to " : "Forward to ") + target + " (\(key))"
        } else {
            toolTip = isBack ? "No session to go back to (\(key))" : "No session to go forward to (\(key))"
        }
        setAccessibilityLabel(isBack ? "Back" : "Forward")
        setAccessibilityHelp(toolTip)
        setAccessibilityEnabled(isEnabled)
        if !isEnabled { pressed = false; hovering = false }
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { if isEnabled { hovering = true } }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        if isEnabled && (hovering || pressed) {
            NSColor.labelColor.withAlphaComponent(pressed ? 0.16 : 0.08).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5).fill()
        }
        let color = isEnabled ? NSColor.secondaryLabelColor : NSColor.tertiaryLabelColor
        draw(symbol: isBack ? "chevron.left" : "chevron.right", size: 11, weight: .semibold, color: color,
             in: NSRect(x: 2, y: 0, width: 16, height: bounds.height))
        draw(symbol: "chevron.down", size: 7, weight: .bold, color: color,
             in: NSRect(x: Self.arrowX, y: 0, width: 10, height: bounds.height))
    }

    private func draw(symbol: String, size: CGFloat, weight: NSFont.Weight, color: NSColor, in r: NSRect) {
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: weight).applying(.init(paletteColors: [color]))
        guard let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else { return }
        let s = img.size
        img.draw(in: NSRect(x: r.midX - s.width / 2, y: r.midY - s.height / 2, width: s.width, height: s.height))
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        let p = convert(event.locationInWindow, from: nil)
        if p.x >= Self.arrowX { showMenu(); return }
        pressed = true
        // Held down: the menu. Let go first: one step.
        let deadline = Date().addingTimeInterval(0.45)
        while true {
            guard let ev = window?.nextEvent(matching: [.leftMouseUp, .leftMouseDragged], until: deadline, inMode: .eventTracking, dequeue: true) else {
                pressed = false
                showMenu()
                return
            }
            if ev.type == .leftMouseUp {
                pressed = false
                if bounds.contains(convert(ev.locationInWindow, from: nil)) { step() }
                return
            }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        showMenu()
    }

    override func accessibilityPerformPress() -> Bool { step(); return true }
    override func accessibilityPerformShowMenu() -> Bool { showMenu(); return true }

    /// One step back (forward), as ⌘[ (⌘]).
    func step() {
        guard isEnabled else { return }
        if isBack { SessionHistory.shared.goBack("the ‹ button in the title bar") } else { SessionHistory.shared.goForward("the › button in the title bar") }
    }

    /// The sessions behind (newest first) or ahead (nearest first).
    func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let back = isBack
        for e in SessionHistory.shared.entries(back: back) {
            let item = SessionsClosureMenuItem(title: e.title) {
                if back {
                    SessionHistory.shared.jump(toBack: e.index, via: "the ‹ menu in the title bar")
                } else {
                    SessionHistory.shared.jump(toForward: e.index, via: "the › menu in the title bar")
                }
            }
            if e.closed { item.toolTip = "Closed. Choose it to open it again." }
            menu.addItem(item)
        }
        if menu.items.isEmpty {
            let none = NSMenuItem(title: back ? "No sessions behind" : "No sessions ahead", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        return menu
    }

    func showMenu() {
        guard isEnabled else { return }
        let menu = buildMenu()
        openMenu = menu
        hovering = false
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: isFlipped ? bounds.maxY + 4 : -4), in: self)
        openMenu = nil
    }
}

/// A menu item that runs a closure.
final class SessionsClosureMenuItem: NSMenuItem {
    private let run: () -> Void
    init(title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("not used") }
    @objc private func fire() { run() }
}
