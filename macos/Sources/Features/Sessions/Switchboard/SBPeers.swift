import AppKit
import Foundation
import Network

/// The sessions of your other machines, in this Mac's sidebar, as the iPhone app shows them.
///
/// Calvin, 2026-12-10: "When I open switchboard from my MacBook Air I want to see all sessions
/// across all machines like I do on the iOS app. Can you make that?"
///
/// - It is the iPhone app's Link layer (MacHub, MacLink, RowCache in simplero-switchboard-ios),
///   brought to the Mac. It connects to every other machine Simplero lists (`SBAccount.machines`):
///   the other Macs (their SBRemote) and the nodes (switchboard-serve on om01, m4).
/// - Each connection is a WebSocket over Tailscale, signed in with this Mac's Simplero mobile key.
///   The other machine checks the key and the Tailscale login, as it does for the phone.
/// - The rows merge as on the iPhone: a session that a Mac and a node both list shows once, from
///   the node. A session this Mac already shows itself does not show again.
/// - A machine that does not answer keeps its last rows, dimmed and marked "Offline".
/// - A click on a row opens its conversation in place of the terminal (`openKey`). The reply box
///   sends through the protocol's "send", with an id ("cid"), so a repeat is not typed twice.
/// - Not signed in: no connection to anything.
/// - Checks: SWITCHBOARD_PEERS=<a JSON file> gives the machines and the key instead of Simplero
///   ({"key": "…", "machines": [{"id", "name", "ip", "port", "online"}]}).
@MainActor
final class SBPeers: ObservableObject {
    static let shared = SBPeers()

    /// The remote session that shows in place of the terminal (its peer key), or nil.
    @Published private(set) var openKey: String?

    /// One machine to connect to.
    struct Peer: Equatable {
        var id: String
        var name: String
        var host: String?
        var port: Int
        var online: Bool
    }

    private var peers: [Peer] = []
    private var links: [String: SBPeerLink] = [:]
    private var targets: [String: SBPeerLink.Target] = [:]
    /// Each machine's last rows (also from earlier runs), for when it does not answer.
    private var cache: [String: Cached] = [:]
    private var cacheDirty = false
    private var started = false
    private var publishSoon = false
    private var monitor: NWPathMonitor?
    private var lastPath: NWPath.Status?

    struct Cached {
        var name: String?
        var node: Bool
        var at: Double
        var rows: [[String: Any]]
    }

    private static let env = ProcessInfo.processInfo.environment
    /// For checks: the machines and the key come from this file, never from Simplero.
    static let testFile: String? = env["SWITCHBOARD_PEERS"].flatMap { $0.isEmpty ? nil : $0 }
    static let cacheFile = SBPaths.data + "/peer-rows.json"
    static let prefix = "peer:"

    // MARK: Start

    func start() {
        guard !started else { return }
        started = true
        loadCache()
        // A new network (Wi-Fi, Tailscale on): try every machine now.
        let m = NWPathMonitor()
        m.pathUpdateHandler = { path in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let peers = SBPeers.shared
                    if path.status == .satisfied, peers.lastPath != nil { peers.wake() }
                    peers.lastPath = path.status
                }
            }
        }
        m.start(queue: .global(qos: .utility))
        monitor = m
        // The Mac woke up: its connections are likely dead.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                SBPeers.shared.wake()
                if SBPeers.testFile == nil { Task { await SBAccount.shared.loadMachines() } }
            }
        }
        update()
        if Self.testFile != nil {
            Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
                MainActor.assumeIsolated { SBPeers.shared.update() }
            }
        }
    }

    // MARK: Which machines

    /// What every connection signs in with; nil: not signed in.
    private func credentials() -> (key: String, server: String)? {
        if let f = Self.testFile {
            guard let d = FileManager.default.contents(atPath: f),
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let k = j["key"] as? String, !k.isEmpty else { return nil }
            return (k, SBAccount.server)
        }
        return SBAccount.shared.currentKey.map { ($0, SBAccount.server) }
    }

    /// The other machines, by name. Never this Mac itself.
    private func wanted() -> [Peer] {
        var list: [Peer]
        if let f = Self.testFile {
            let j = FileManager.default.contents(atPath: f).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            list = ((j?["machines"] as? [[String: Any]]) ?? []).compactMap { m in
                guard let id = m["id"] as? String else { return nil }
                let ip = (m["ip"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                return Peer(id: id, name: m["name"] as? String ?? "Mac", host: ip,
                            port: (m["port"] as? NSNumber)?.intValue ?? 4480, online: m["online"] as? Bool ?? true)
            }
        } else {
            list = SBAccount.shared.machines.map { m in
                Peer(id: m.id, name: m.name, host: m.ip.isEmpty ? nil : m.ip, port: m.port ?? 4480, online: m.online)
            }
        }
        return list.filter { $0.id != SBAccount.machineID }
            .sorted { ($0.name.localizedLowercase, $0.id) < ($1.name.localizedLowercase, $1.id) }
    }

    /// Connect to the machines that are online, drop the ones that went away. Called each time
    /// Simplero's list comes (SBAccount.loadMachines), and on sign-out.
    func update() {
        guard started else { return }
        let want = wanted()
        guard let cred = credentials() else {
            // Signed out: no connection, and no last rows either.
            for id in links.keys { drop(id) }
            peers = []
            if !cache.isEmpty { cache = [:]; cacheDirty = true; saveCache() }
            if openKey != nil { close() }
            changed()
            return
        }
        peers = want
        // A machine that went away loses its connection. One Simplero calls offline but that
        // still answers keeps it until it drops.
        for (id, link) in links {
            let p = want.first { $0.id == id }
            let keep = p.map { ($0.online && $0.host != nil) || link.status == .connected } ?? false
            if !keep { drop(id) }
        }
        let device = Host.current().localizedName ?? "Mac"
        for p in want where p.online {
            guard let host = p.host else { continue }
            let target = SBPeerLink.Target(host: host, port: p.port, key: cred.key, server: cred.server, device: device, name: p.name)
            let link = links[p.id] ?? SBPeerLink(id: p.id)
            if links[p.id] == nil {
                link.changed = { [weak self] in self?.linkChanged(p.id) }
                links[p.id] = link
            }
            // Only a new machine or a changed address connects again: one that said no keeps saying no.
            if targets[p.id] != target {
                targets[p.id] = target
                link.connect(target)
            }
        }
        // Rows of machines Simplero no longer lists go (not before the list came at all).
        let ids = Set(want.map(\.id))
        if !want.isEmpty, cache.keys.contains(where: { !ids.contains($0) }) {
            cache = cache.filter { ids.contains($0.key) }
            cacheDirty = true
        }
        changed()
    }

    private func drop(_ id: String) {
        links[id]?.disconnect()
        links[id] = nil
        targets[id] = nil
    }

    /// The Mac woke up, or the network changed: connect now what is not connected.
    func wake() {
        for l in links.values { l.wake() }
    }

    private func linkChanged(_ id: String) {
        if let l = links[id], l.status == .connected {
            cache[id] = Cached(name: l.macName, node: l.isNode, at: Date().timeIntervalSince1970, rows: l.rows)
            cacheDirty = true
        }
        changed()
    }

    /// Rows or states changed: the sidebar again (at most a few times a second), the cache later.
    /// Only when what the sidebar shows changed: a node's rows of sessions this Mac shows itself
    /// change every second while they work, and the sidebar leaves those out anyway.
    private func changed() {
        guard !publishSoon else { return }
        publishSoon = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            MainActor.assumeIsolated {
                let p = SBPeers.shared
                p.publishSoon = false
                if p.shownData(localKeys: p.lastLocalKeys) != p.lastShown { Switchboard.shared.publish() }
                p.saveCacheLater()
            }
        }
    }

    /// The local keys of the sidebar's last payload, and what it showed of the other machines.
    private var lastLocalKeys: Set<String> = []
    private var lastShown: Data?

    private func shownData(localKeys: Set<String>) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["g": groups(localKeys: localKeys), "o": openKey ?? ""], options: [.sortedKeys])
    }

    /// The sidebar's part (Switchboard.publish): the groups, and the session open in place of the terminal.
    func sidebarPart(localKeys: Set<String>) -> [String: Any] {
        lastLocalKeys = localKeys
        lastShown = shownData(localKeys: localKeys)
        return ["peers": groups(localKeys: localKeys), "peerOpen": openKey ?? NSNull()]
    }

    // MARK: The rows

    /// One machine's rows as they came: live, or its last ones.
    struct Source {
        var id: String
        var name: String
        var rows: [[String: Any]]
        var node: Bool
        var alias: String?
        var connected: Bool
        /// Not live: the machine does not answer, so these are its last rows.
        var stale: Bool
    }

    var sources: [Source] {
        peers.compactMap { p in
            let link = links[p.id]
            // Simplero's name, as the iPhone shows it ("calvins-mbp-16-m5", "om01"); the one it gave
            // when it connected goes along, for the merge.
            let name = p.name
            if let l = link, l.status == .connected || !l.rows.isEmpty {
                return Source(id: p.id, name: name, rows: l.rows, node: l.isNode, alias: l.macName,
                              connected: l.status == .connected, stale: l.status != .connected && l.status != .connecting)
            }
            if let c = cache[p.id] {
                return Source(id: p.id, name: name, rows: c.rows, node: c.node, alias: c.name, connected: false,
                              stale: link?.status != .connecting)
            }
            return nil
        }
    }

    /// Every source's rows, each session once (the iPhone's MacHub.merge). A Mac lists the
    /// sessions of its other machines too ("m"): when that machine's node answers and lists the
    /// same session, the node's row stays and the Mac's goes. A session that a live source lists
    /// does not show from another source's last rows.
    nonisolated static func merge(_ sources: [Source]) -> [(source: Int, row: [String: Any])] {
        var nodeKeys: [String: Set<String>] = [:]
        for src in sources where src.node && !src.stale {
            let keys = Set(src.rows.compactMap { $0["k"] as? String })
            for n in Set([src.name, src.alias].compactMap { $0?.lowercased() }) { nodeKeys[n, default: []].formUnion(keys) }
        }
        let live = Set(sources.filter { !$0.stale }.flatMap { $0.rows.compactMap { $0["k"] as? String } })
        var out: [(Int, [String: Any])] = []
        var seen = Set<String>()
        for (i, src) in sources.enumerated() {
            for r in src.rows {
                guard let k = r["k"] as? String else { continue }
                if !src.node, let m = (r["m"] as? String)?.lowercased(), nodeKeys[m]?.contains(k) == true { continue }
                if src.stale, live.contains(k) { continue }
                // Two Macs that list the same session (another machine's, over ssh): the first.
                guard seen.insert(k).inserted else { continue }
                out.append((i, r))
            }
        }
        return out
    }

    static func peerKey(_ machine: String, _ key: String) -> String { prefix + machine + "|" + key }

    static func isPeer(_ k: String) -> Bool { k.hasPrefix(prefix) }

    /// "peer:<machine>|<key>" → the machine and the session's key there.
    static func split(_ k: String) -> (machine: String, key: String)? {
        guard isPeer(k), let bar = k.firstIndex(of: "|") else { return nil }
        let machine = String(k[k.index(k.startIndex, offsetBy: prefix.count)..<bar])
        return (machine, String(k[k.index(after: bar)...]))
    }

    /// For the sidebar (payload "peers"): one group per machine, by name, with its running sessions,
    /// minus the ones this Mac shows itself (`localKeys`). A row keeps the other machine's fields;
    /// its key becomes a peer key ("rk" is the key there), and it has no terminal here.
    func groups(localKeys: Set<String>) -> [[String: Any]] {
        let srcs = sources
        var rowsBy: [Int: [[String: Any]]] = [:]
        for (i, r) in Self.merge(srcs) {
            guard let k = r["k"] as? String, !localKeys.contains(k) else { continue }
            let running = r["o"] as? Bool == true && r["el"] as? Bool != true
            // A Mac's row of a session on another of its machines, with no terminal on that Mac: it runs there.
            let there = r["el"] as? Bool == true && (r["m"] as? String).map { !$0.isEmpty } == true
            guard running || there else { continue }
            var row = r
            for f in ["sf", "pn", "fa", "ar", "bt", "bl", "ci", "cn", "tx"] { row.removeValue(forKey: f) }
            row["k"] = Self.peerKey(srcs[i].id, k)
            row["rk"] = k
            row["o"] = true
            row["el"] = false
            row["be"] = "ghostty"
            rowsBy[i, default: []].append(row)
        }
        return srcs.enumerated().compactMap { i, src in
            guard let rows = rowsBy[i], !rows.isEmpty else { return nil }
            return ["id": src.id, "n": src.name, "off": src.stale, "s": rows]
        }
    }

    /// Search (the sidebar's box): the other machines' sessions whose name, title or goal has every
    /// word, running or not. Not the ones open on this Mac (`localOpen`), and not a closed one this
    /// Mac also lists (`localAll`): this Mac's own row shows it. Running ones first, then the
    /// newest. Each row is a peer row ("pm": its machine's name); a click shows its conversation,
    /// and a reply there starts a closed session on its machine, as from the phone.
    /// (Calvin, 2026-12-18, on the MacBook Air: "When I search for ios-coach2 on my mb air, I don't
    /// find anything, although that session exists on eithre m5 or om01".)
    func search(_ words: [String], localOpen: Set<String>, localAll: Set<String>, limit: Int = 40) -> [[String: Any]] {
        guard !words.isEmpty else { return [] }
        let srcs = sources
        var hits: [(Int, Int, Int, [String: Any])] = []
        for (i, r) in Self.merge(srcs) {
            guard let k = r["k"] as? String, !localOpen.contains(k), r["ar"] as? Bool != true else { continue }
            let name = (r["n"] as? String ?? "").lowercased()
            let hay = [name, (r["t"] as? String ?? "").lowercased(), (r["gl"] as? String ?? "").lowercased()].joined(separator: " \n ")
            guard words.allSatisfy({ hay.contains($0) }) else { continue }
            let running = r["o"] as? Bool == true && r["el"] as? Bool != true
                || r["el"] as? Bool == true && (r["m"] as? String).map { !$0.isEmpty } == true
            if !running, localAll.contains(k) { continue }
            var row = r
            for f in ["sf", "pn", "fa", "ar", "bt", "bl", "ci", "cn", "tx"] { row.removeValue(forKey: f) }
            row["k"] = Self.peerKey(srcs[i].id, k)
            row["rk"] = k
            row["o"] = running
            row["el"] = false
            row["be"] = "ghostty"
            row["pm"] = srcs[i].name
            row["poff"] = srcs[i].stale
            let nameHit = words.allSatisfy { name.contains($0) }
            hits.append((running ? 0 : 1, nameHit ? 0 : 1, -(r["la"] as? Int ?? 0), row))
        }
        hits.sort { ($0.0, $0.1, $0.2) < ($1.0, $1.1, $1.2) }
        return hits.prefix(limit).map(\.3)
    }

    /// The peer row of a peer key, with whether its machine answers.
    func row(_ k: String) -> (row: [String: Any], link: SBPeerLink?, off: Bool)? {
        guard let (mid, key) = Self.split(k) else { return nil }
        let link = links[mid]
        if let l = link, let r = l.rows.first(where: { $0["k"] as? String == l.currentKey(key) }) {
            return (r, l, l.status != .connected)
        }
        if let r = cache[mid]?.rows.first(where: { $0["k"] as? String == key }) { return (r, link, true) }
        return nil
    }

    // MARK: The conversation of a remote session

    /// A click on a remote row: its conversation shows in place of the terminal.
    func open(_ k: String) {
        guard let (mid, key) = Self.split(k) else { return }
        if let old = openKey, old != k, let (om, ok) = Self.split(old) { links[om]?.leave(ok) }
        openKey = k
        let sf = row(k)?.row["sf"] as? String
        links[mid]?.watch(key, surface: sf)
        changed()
        SessionsWeb.conv.show(k)
        SessionsWeb.banner.refreshContext()
    }

    /// Back to this Mac's own sessions.
    func close() {
        guard let k = openKey else { return }
        if let (mid, key) = Self.split(k) { links[mid]?.leave(key) }
        openKey = nil
        changed()
        SessionsWeb.banner.refreshContext()
    }

    /// The panel above (switchboard-panel.html) shows the session of another machine that is in
    /// front, not the terminal under it: its row ("pm": its machine), and whether its terminal
    /// screen shows. (Calvin, 2026-12-18, on the MacBook Air: "The conversation/terminal toggle at
    /// the top does nothing on my MBA for sessions running on M5.")
    func panelContext() -> [String: Any]? {
        guard let k = openKey, let (mid, _) = Self.split(k), let r = row(k) else { return nil }
        var x = r.row
        for f in ["sf", "pn", "fa", "ar", "bt", "bl", "ci", "cn", "tx"] { x.removeValue(forKey: f) }
        x["k"] = k
        x["pm"] = peers.first { $0.id == mid }?.name ?? "another machine"
        x["poff"] = r.off
        return ["row": x, "screen": links[mid]?.wantsScreen ?? false]
    }

    /// Conversation | Terminal for another machine's session: the panel's switch, ⌘J, or the
    /// page's own button. The page and the panel follow.
    func setScreen(_ k: String, _ on: Bool) {
        guard let (mid, _) = Self.split(k) else { return }
        links[mid]?.showScreen(on)
        guard openKey == k else { return }
        SessionsWeb.conv.webView.evaluateJavaScript("window.Conv && Conv.setScreen && Conv.setScreen(\(on))")
        SessionsWeb.banner.refreshContext()
    }

    /// ⌘J while another machine's session is in front.
    func toggleScreen() {
        guard let k = openKey, let (mid, _) = Self.split(k) else { return }
        setScreen(k, !(links[mid]?.wantsScreen ?? false))
    }

    /// The conversation page asks for its items (SBConvView.items): all, or what is new. With the
    /// terminal's screen while the page shows it.
    func items(_ k: String, fresh: Bool) -> [String: Any] {
        // Closed (a session of this Mac is in front now): the page may still ask; nothing is watched.
        guard openKey == k else { return ["k": k, "items": []] }
        guard let (mid, key) = Self.split(k), let link = links[mid] else {
            return ["k": k, "items": [], "none": "This machine does not answer. Its conversation shows once it does."]
        }
        if link.watchedKey == nil || link.watchedKey != link.currentKey(key) { link.watch(key, surface: row(k)?.row["sf"] as? String) }
        var out: [String: Any] = ["k": k, "items": link.takeItems(all: fresh), "fresh": fresh]
        if link.wantsScreen { out["screen"] = link.screen }
        if !link.loaded {
            out["none"] = link.status == .connected ? "" : "This machine does not answer. Its conversation shows once it does."
        } else if link.noConversation, link.itemCount == 0 {
            out["none"] = "This session has no conversation yet. Switch to Terminal to see its screen."
        }
        return out
    }

    /// The terminal's screen on (the page's Terminal) or off.
    func showScreen(_ k: String, _ on: Bool) {
        guard let (mid, _) = Self.split(k) else { return }
        links[mid]?.showScreen(on)
    }

    /// The reply box: typed into the session there, with Return. The same id ("cid") on every try,
    /// so the other machine types it once. Files (dropped or pasted on the page) go there first, as
    /// the phone sends them ("put"); the message names them by their paths there, and for a session
    /// on yet another machine (om01) that machine copies them on. (Calvin, 2026-12-18: "I also
    /// cannot drag an image into the conversation, like I can on the phone".)
    func send(_ k: String, _ text: String, files: [String] = []) async -> (ok: Bool, message: String) {
        guard let (mid, key) = Self.split(k) else { return (false, "Which session?") }
        let cid = UUID().uuidString.lowercased()
        var last = "Not connected to that machine."
        var there: [String]? = files.isEmpty ? [] : nil
        for attempt in 0..<6 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: UInt64(min(8, 1 << attempt)) * 1_000_000_000) }
            guard let link = links[mid] else { break }
            if link.status != .connected { link.wake(); continue }
            if there == nil {
                var got: [String] = []
                var failed: (message: String, lost: Bool)?
                for f in files {
                    let u = await Self.upload(link, f)
                    guard let p = u.path else { failed = (u.message, u.lost); break }
                    got.append(p)
                }
                if let failed {
                    last = failed.message
                    if failed.lost { continue }
                    break
                }
                there = got
            }
            let sf = row(k)?.row["sf"] as? String
            let r = await link.request(["t": "send", "k": link.currentKey(key), "sf": sf ?? NSNull(), "text": text, "files": there ?? [],
                                        "cid": cid], timeout: 20)
            if r.ok { return (true, r.message) }
            last = r.message
            // It is still typing it ("busy"), or the answer got lost: try again with the same id.
            // Any other no (the session is gone) stands.
            guard r.fields["busy"] as? Bool == true || r.lost else { break }
        }
        return (false, last)
    }

    /// One file to that machine, in 512 KB parts (as the phone sends them): its path there.
    static func upload(_ link: SBPeerLink, _ path: String) async -> (path: String?, message: String, lost: Bool) {
        let name = (path as NSString).lastPathComponent
        let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.intValue ?? -1
        guard size >= 0, let fh = FileHandle(forReadingAtPath: path) else { return (nil, "Switchboard could not read \(name).", false) }
        defer { try? fh.close() }
        guard size <= 500 << 20 else { return (nil, "\(name) is too big (more than 500 MB).", false) }
        let up = UUID().uuidString.lowercased(), part = 512 << 10
        var seq = 0, sent = 0
        while true {
            let data = fh.readData(ofLength: part)
            sent += data.count
            let last = sent >= size || data.count < part
            let r = await link.request(["t": "put", "up": up, "name": name, "seq": seq, "last": last,
                                        "data": data.base64EncodedString()], timeout: 60)
            guard r.ok else { return (nil, r.message.isEmpty ? "\(name) did not get to that machine." : r.message, r.lost) }
            if last {
                guard let p = r.fields["path"] as? String, !p.isEmpty else { return (nil, "\(name) did not get to that machine.", false) }
                return (p, "", false)
            }
            seq += 1
        }
    }

    /// Keys for the terminal there: "esc", "ctrl-c", "enter", "up", "down", "1"…
    func keys(_ k: String, _ keys: [String]) async -> (ok: Bool, message: String) {
        guard let (mid, key) = Self.split(k), let link = links[mid] else { return (false, "Not connected to that machine.") }
        let sf = row(k)?.row["sf"] as? String
        let r = await link.request(["t": "keys", "k": link.currentKey(key), "sf": sf ?? NSNull(), "keys": keys])
        return (r.ok, r.message)
    }

    // MARK: The last rows, on disk

    private func loadCache() {
        guard let d = FileManager.default.contents(atPath: Self.cacheFile),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: [String: Any]] else { return }
        for (id, c) in j {
            cache[id] = Cached(name: c["n"] as? String, node: c["node"] as? Bool == true,
                               at: (c["at"] as? NSNumber)?.doubleValue ?? 0, rows: c["s"] as? [[String: Any]] ?? [])
        }
    }

    private var savedAt: Double = 0

    /// At most every 15 s: rows change every second while an agent works.
    private func saveCacheLater() {
        guard cacheDirty else { return }
        let wait = max(0, 15 - (Date().timeIntervalSince1970 - savedAt))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            MainActor.assumeIsolated { SBPeers.shared.saveCache() }
        }
    }

    private func saveCache() {
        guard cacheDirty else { return }
        cacheDirty = false
        savedAt = Date().timeIntervalSince1970
        var j: [String: Any] = [:]
        for (id, c) in cache { j[id] = ["n": c.name ?? NSNull(), "node": c.node, "at": c.at, "s": c.rows] }
        guard let d = try? JSONSerialization.data(withJSONObject: j) else { return }
        _ = SBFiles.writeAtomic(d, Self.cacheFile)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.cacheFile)
    }

    // MARK: Checks

    /// For checks (GET /sb/peers): each machine, its connection, its rows, and what is open.
    func check() -> [String: Any] {
        let srcs = sources
        return [
            "open": openKey ?? NSNull(),
            "machines": peers.map { p -> [String: Any] in
                let l = links[p.id]
                return ["id": p.id, "name": p.name, "online": p.online, "status": l.map { "\($0.status)" } ?? "none",
                        "mac": l?.macName ?? NSNull(), "node": l?.isNode ?? false, "rows": l?.rows.count ?? 0,
                        "cached": cache[p.id]?.rows.count ?? 0, "watch": l?.watchedKey ?? NSNull(),
                        "items": l?.itemCount ?? 0, "stale": srcs.first { $0.id == p.id }?.stale ?? NSNull()]
            },
        ]
    }
}

/// The connection to one other machine: a WebSocket to its Switchboard (a Mac's SBRemote, or a
/// node's switchboard-serve) over Tailscale. It is the iPhone's MacLink, with what the sidebar and
/// the conversation view use: the rows, one watched conversation, its screen, send and keys.
/// It uses Network.framework, not URLSession: App Transport Security blocks a plain ws:// to an
/// address in URLSession.
@MainActor
final class SBPeerLink {
    enum Status: Equatable, CustomStringConvertible {
        case off
        case connecting
        case connected
        /// Lost or could not connect; it tries again by itself.
        case offline(String)
        /// The machine said no; trying again does not help until something changes.
        case denied(String)

        var description: String {
            switch self {
            case .off: return "off"
            case .connecting: return "connecting"
            case .connected: return "connected"
            case .offline(let w): return "offline: " + w
            case .denied(let w): return "denied: " + w
            }
        }
    }

    struct Target: Equatable {
        var host: String
        var port: Int
        var key: String
        var server: String
        var device: String
        /// The machine's name, for messages ("om01 doesn't answer").
        var name = ""

        var shown: String { name.isEmpty ? host : name }
    }

    struct Reply {
        var ok: Bool
        var message: String
        var fields: [String: Any] = [:]
        /// No answer came (the connection closed, or it timed out): the message may or may not be there.
        var lost = false
    }

    /// The protocol this Mac speaks as a client (the hello's "v"), as the iPhone.
    static let protocolVersion = 2

    let id: String
    var changed: () -> Void = {}

    private(set) var status: Status = .off
    private(set) var macName: String?
    /// A Switchboard node (another machine's own server), not a Mac.
    private(set) var isNode = false
    private(set) var rows: [[String: Any]] = []

    /// The open session there: its key (it changes when the machine learns the conversation's id),
    /// its conversation, and its terminal screen.
    private(set) var watchedKey: String?
    private var watchedSurface: String?
    private var items: [[String: Any]] = []
    private var itemIndex: [String: Int] = [:]
    /// Items the page has not had yet.
    private var newItems: [[String: Any]] = []
    private(set) var loaded = false
    private(set) var noConversation = false
    private(set) var screen = ""
    private(set) var wantsScreen = false
    /// Keys the machine renamed (a new session's first key → its conversation's key).
    private var moves: [String: String] = [:]

    var itemCount: Int { items.count }

    private var conn: NWConnection?
    private var target: Target?
    private var pending: [Int: CheckedContinuation<Reply, Never>] = [:]
    private var nextID = 1
    private var attempt = 0
    private var generation = 0
    private var lastHeard = Date.distantPast
    private var pinger: Timer?

    init(id: String) { self.id = id }

    // MARK: Connecting

    func connect(_ target: Target) {
        if self.target == target, status == .connected || status == .connecting { return }
        if self.target != nil, self.target != target { forget() }
        self.target = target
        attempt = 0
        open()
    }

    func disconnect() {
        target = nil
        close()
        status = .off
        forget()
    }

    private func forget() {
        rows = []
        macName = nil
        isNode = false
    }

    /// Connect now if it is not; a connection that looks open gets a ping now, not in 20 s.
    func wake() {
        guard target != nil else { return }
        switch status {
        case .connected: sendNow(["t": "ping"])
        case .connecting, .denied: return
        default:
            attempt = 0
            open()
        }
    }

    private func close() {
        generation += 1
        pinger?.invalidate()
        pinger = nil
        conn?.cancel()
        conn = nil
        for (_, c) in pending { c.resume(returning: Reply(ok: false, message: "The connection to that machine closed.", lost: true)) }
        pending = [:]
    }

    private func after(_ seconds: Double, _ f: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated { f() } }
    }

    private func open() {
        close()
        guard let target, let url = URL(string: "ws://\(target.host.contains(":") ? "[\(target.host)]" : target.host):\(target.port)/") else { return }
        status = .connecting
        changed()
        let gen = generation
        // No welcome within 25 s: give up on this try.
        after(25) { [weak self] in
            guard let self, gen == self.generation, self.status == .connecting else { return }
            self.lost("\(target.shown) did not answer.")
        }
        // The hello carries the key in plain text: it goes only to a Tailscale address (WireGuard
        // encrypts it) or this Mac, never to a network that answers every name.
        let host = target.host
        DispatchQueue.global(qos: .utility).async {
            let safe = SBPeerLink.isTailnet(host)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self, gen == self.generation else { return }
                    guard safe else { self.lost("Can't find \(target.shown) on Tailscale. Is Tailscale on?"); return }
                    self.start(url, target, gen)
                }
            }
        }
    }

    private func start(_ url: URL, _ target: Target, _ gen: Int) {
        let params = NWParameters.tcp
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 16 << 20
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        let c = NWConnection(to: .url(url), using: params)
        conn = c
        c.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, gen == self.generation else { return }
                switch state {
                case .ready:
                    // "merge": this Mac shows a session that a Mac and a node both list once, so a node lists all its sessions.
                    self.sendNow(["t": "hello", "key": target.key, "server": target.server, "device": target.device,
                                  "v": Self.protocolVersion, "merge": true])
                    self.lastHeard = Date()
                    self.listen(c, gen)
                    self.pinger = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
                        MainActor.assumeIsolated { self?.ping(gen) }
                    }
                case .waiting(let e), .failed(let e):
                    self.lost(Self.describe(e, target.shown))
                case .cancelled:
                    break
                default:
                    break
                }
            }
        }
        c.start(queue: .main)
    }

    /// Every 20 s a ping; both a Mac and a node answer "pong". Nothing heard for 50 s: gone
    /// (a machine that sleeps or leaves the network says nothing, the connection just goes quiet).
    private func ping(_ gen: Int) {
        guard gen == generation else { return }
        if status == .connected, Date().timeIntervalSince(lastHeard) > 50 {
            lost("\(target?.shown ?? "That machine") stopped answering. Is it awake?")
            return
        }
        sendNow(["t": "ping"])
    }

    private func listen(_ c: NWConnection, _ gen: Int) {
        c.receiveMessage { [weak self] data, context, _, error in
            MainActor.assumeIsolated {
                guard let self, gen == self.generation else { return }
                if let error { self.lost(Self.describe(error, self.target?.shown ?? "That machine")); return }
                if let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata,
                   meta.opcode == .close {
                    if case .denied = self.status { return }
                    self.lost("\(self.target?.shown ?? "That machine") closed the connection.")
                    return
                }
                self.lastHeard = Date()
                if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { self.handle(obj) }
                if gen == self.generation, self.conn === c { self.listen(c, gen) }
            }
        }
    }

    private func lost(_ why: String) {
        if case .denied = status { return }
        close()
        status = .offline(why)
        changed()
        guard target != nil else { return }
        attempt += 1
        let delay = min(30.0, pow(2.0, Double(min(attempt, 5))) / 2)
        let gen = generation
        after(delay) { [weak self] in
            guard let self, gen == self.generation, self.target != nil else { return }
            self.open()
        }
    }

    nonisolated static func describe(_ error: NWError, _ host: String) -> String {
        switch error {
        case .posix(let code) where code == .ECONNREFUSED: return "\(host) doesn't answer. Is Switchboard running there?"
        case .posix(let code) where code == .ETIMEDOUT: return "\(host) took too long to answer. Is it awake?"
        case .posix(let code) where code == .ECONNRESET || code == .ENODATA: return "\(host) closed the connection."
        case .dns: return "Can't find \(host). Is Tailscale on?"
        default: return "Lost the connection to \(host) (\(error))."
        }
    }

    nonisolated static func describe(_ error: Error, _ host: String) -> String {
        if let e = error as? NWError { return describe(e, host) }
        return "Lost the connection to \(host)."
    }

    // MARK: Is it on Tailscale (the iPhone's MacLink.isTailnet)

    /// True when every address of `host` is on Tailscale (100.64.0.0/10, fd7a:115c:a1e0::/48) or
    /// this Mac, and for any other address than this Mac, Tailscale is up here (a utun interface
    /// that holds a Tailscale address). A Wi-Fi can hand out 100.x addresses too, on its own interface.
    nonisolated static func isTailnet(_ host: String) -> Bool {
        let found = addresses(of: host)
        guard !found.isEmpty, found.allSatisfy(isTailnetAddress) else { return false }
        return found.allSatisfy(isLoopback) || tailscaleIsUp()
    }

    nonisolated static func isLoopback(_ a: [UInt8]) -> Bool {
        a.count == 4 ? a[0] == 127 : a == [UInt8](repeating: 0, count: 15) + [1]
    }

    nonisolated static func isTailnetAddress(_ a: [UInt8]) -> Bool {
        switch a.count {
        case 4: return a[0] == 127 || (a[0] == 100 && a[1] & 0xC0 == 64)
        case 16: return a == [UInt8](repeating: 0, count: 15) + [1] || a.starts(with: [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0])
        default: return false
        }
    }

    nonisolated static func tailscaleIsUp() -> Bool {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return false }
        defer { freeifaddrs(first) }
        for ifa in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int(ifa.pointee.ifa_flags)
            guard flags & Int(IFF_UP) != 0, flags & Int(IFF_RUNNING) != 0, let sa = ifa.pointee.ifa_addr,
                  String(cString: ifa.pointee.ifa_name).hasPrefix("utun") else { continue }
            if let b = bytes(sa), isTailnetAddress(b), !isLoopback(b) { return true }
        }
        return false
    }

    nonisolated static func addresses(of host: String) -> [[UInt8]] {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return [] }
        defer { freeaddrinfo(first) }
        return sequence(first: first, next: { $0.pointee.ai_next }).compactMap { $0.pointee.ai_addr.flatMap(bytes) }
    }

    nonisolated private static func bytes(_ sa: UnsafeMutablePointer<sockaddr>) -> [UInt8]? {
        switch Int32(sa.pointee.sa_family) {
        case AF_INET:
            return sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in withUnsafeBytes(of: sin.pointee.sin_addr) { Array($0) } }
        case AF_INET6:
            return sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in withUnsafeBytes(of: sin6.pointee.sin6_addr) { Array($0) } }
        default:
            return nil
        }
    }

    // MARK: Messages from the machine

    private func handle(_ m: [String: Any]) {
        switch m["t"] as? String {
        case "welcome":
            status = .connected
            attempt = 0
            macName = m["mac"] as? String
            isNode = m["node"] as? Bool == true
            // The machine forgets what we watched when the connection dropped.
            if let k = watchedKey { sendNow(["t": "watch", "k": k, "sf": watchedSurface ?? NSNull(), "screen": wantsScreen]) }
            changed()
        case "denied":
            let why = m["why"] as? String ?? "That machine said no."
            close()
            status = .denied(why)
            changed()
        case "sessions":
            // The whole list first, then only the rows that changed and the keys that left.
            let got = (m["s"] as? [[String: Any]]) ?? []
            let full = m["full"] as? Bool ?? true
            rows = Self.merged(rows, got, full: full, gone: m["gone"] as? [String] ?? [])
            changed()
        case "conv":
            guard m["k"] as? String == watchedKey, let got = m["items"] as? [[String: Any]] else { return }
            if m["reset"] as? Bool == true {
                items = []
                itemIndex = [:]
                newItems = []
                // "none": the machine looked for this session's conversation and found none (yet).
                noConversation = m["none"] as? Bool == true
            }
            for it in got {
                guard let id = it["id"] as? String else { continue }
                if let i = itemIndex[id] { items[i] = it } else { itemIndex[id] = items.count; items.append(it) }
                newItems.append(it)
            }
            if items.count > 800 {
                items.removeFirst(items.count - 600)
                itemIndex = Dictionary(items.enumerated().compactMap { i, x in (x["id"] as? String).map { ($0, i) } }, uniquingKeysWith: { a, _ in a })
            }
            if newItems.count > 800 { newItems.removeFirst(newItems.count - 600) }
            loaded = true
        case "screen":
            guard m["k"] as? String == watchedKey else { return }
            screen = m["text"] as? String ?? ""
        case "moved":
            guard let from = m["from"] as? String, let to = m["to"] as? String else { return }
            moves[from] = to
            if from == watchedKey { watchedKey = to }
        case "r":
            guard let id = (m["id"] as? NSNumber)?.intValue, let c = pending.removeValue(forKey: id) else { return }
            c.resume(returning: Reply(ok: m["ok"] as? Bool == true, message: m["msg"] as? String ?? "", fields: m))
        default:
            break
        }
    }

    nonisolated static func merged(_ old: [[String: Any]], _ got: [[String: Any]], full: Bool, gone: [String]) -> [[String: Any]] {
        if full { return got }
        let goneKeys = Set(gone)
        var out = old.filter { !goneKeys.contains($0["k"] as? String ?? "") }
        var index: [String: Int] = [:]
        for (i, r) in out.enumerated() { if let k = r["k"] as? String, index[k] == nil { index[k] = i } }
        for r in got {
            guard let k = r["k"] as? String else { continue }
            if let i = index[k] { out[i] = r } else { index[k] = out.count; out.append(r) }
        }
        return out
    }

    // MARK: Asking the machine

    private func sendNow(_ obj: [String: Any]) {
        guard let conn, let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "message", metadata: [meta])
        conn.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    func request(_ obj: [String: Any], timeout: Double = 20) async -> Reply {
        guard status == .connected, conn != nil else { return Reply(ok: false, message: "Not connected to that machine.", lost: true) }
        let id = nextID
        nextID += 1
        var o = obj
        o["id"] = id
        return await withCheckedContinuation { c in
            pending[id] = c
            sendNow(o)
            after(timeout) { [weak self] in
                guard let self, let c = self.pending.removeValue(forKey: id) else { return }
                c.resume(returning: Reply(ok: false, message: "That machine did not answer.", lost: true))
            }
        }
    }

    /// The key the machine uses now for a session first known as `key`.
    func currentKey(_ key: String) -> String {
        var k = key
        var seen: Set<String> = [k]
        while let next = moves[k], seen.insert(next).inserted { k = next }
        return k
    }

    /// Show this session's conversation (nil: none). The screen comes only while `showScreen` is on.
    func watch(_ key: String?, surface: String?) {
        let key = key.map(currentKey)
        guard key != watchedKey else { return }
        watchedKey = key
        watchedSurface = surface
        wantsScreen = false
        items = []
        itemIndex = [:]
        newItems = []
        screen = ""
        loaded = false
        noConversation = false
        sendNow(["t": "watch", "k": key ?? NSNull(), "sf": surface ?? NSNull(), "screen": false])
    }

    /// The conversation view closes: stop watching this session (only this one).
    @discardableResult
    func leave(_ key: String) -> String {
        let k = currentKey(key)
        if watchedKey == k { watch(nil, surface: nil) }
        return k
    }

    func showScreen(_ on: Bool) {
        guard on != wantsScreen else { return }
        wantsScreen = on
        if on { screen = "" }
        sendNow(["t": "screen", "on": on])
    }

    /// The conversation for the page: all of it, or what came since it last asked.
    func takeItems(all: Bool) -> [[String: Any]] {
        defer { newItems = [] }
        return all ? items : newItems
    }
}
