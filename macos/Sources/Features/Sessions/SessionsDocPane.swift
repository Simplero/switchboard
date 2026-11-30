import AppKit
import SwiftUI
import WebKit

/// The browser next to a session (SessionsBrowser.swift): every link the session's terminal
/// opens, and every link you click in the panel, opens as a tab on the right of the terminal,
/// beside the work it belongs to. Each session has its own tabs and note; they stay while you
/// switch sessions and come back with the session.
@MainActor
final class SessionsDocPanes: ObservableObject {
    static let shared = SessionsDocPanes()

    /// Session id (TerminalController.sessionsWorkspace) → its browser.
    @Published var browsers: [String: SessionBrowser] = [:]
    /// Session id → the tab in front of its browser (no entry while the browser has no tabs).
    var pages: [String: DocPage] { browsers.compactMapValues { $0.front } }
    /// Every tab of every browser.
    var allPages: [DocPage] { browsers.values.flatMap { $0.tabs } }
    /// A page of Switchboard's own in the pane, over the Doc (SBTools): "board" or "session".
    @Published var tool: String?

    /// Simplero Docs: the share host, and Docs in the admin.
    nonisolated static func isDoc(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        if host == "doc.simplero.me" || host == "doc.simplero.me.test" { return true }   // .test: the development server
        return (host == "simplero.com" || host.hasSuffix(".simplero.com")) && url.path.hasPrefix("/admin/docs")
    }

    /// Open a link as a tab in the browser of a session. The browser opens; the keyboard stays
    /// where it is (you may be typing in the terminal).
    func open(_ url: URL, session ws: String) {
        // In this session (⌘I) is over the browser: close it, so the page you opened is in front.
        if tool == SBToolPage.Kind.session.rawValue { tool = nil }
        browser(ws, create: true)?.open(url)
    }

    /// Close every tab of a session's browser (its note stays).
    func close(session ws: String) {
        browsers[ws]?.closeAll()
    }

    /// The session of the window in front, if it is a session window.
    static var frontSession: String? {
        (NSApp.keyWindow?.windowController as? TerminalController)?.sessionsWorkspace
    }

    /// The session in front, also while Switchboard is not the active app.
    static var shownSession: String? {
        frontSession ?? (SessionsAPI.mainWindow()?.windowController as? TerminalController)?.sessionsWorkspace
    }

    /// Simplero's login page (the pane is not signed in, or its sign-in ran out).
    nonisolated static func isLoginPage(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return (host == "secure.simplero.com" || host == "secure.simplero.test") && url.path == "/login"
    }

    /// A one-time sign-in link to `url`, made with the Mac's Simplero sign-in (Phone Link), the
    /// same as the phone's in-app pages. Nil without a sign-in.
    static func signInURL(for url: URL) async -> URL? {
        guard let key = SBAccount.shared.mobileKey else { return nil }
        var req = URLRequest(url: URL(string: SBAccount.server + "/api/mobile/v1/users/generate_auto_login_url")!)
        req.httpMethod = "POST"
        req.setValue(key, forHTTPHeaderField: "X-API-Key")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["return_to": url.absoluteString])
        req.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let s = j["url"] as? String, let signed = URL(string: s), signed != url else { return nil }
        return signed
    }
}

/// One tab of a session's browser, with its own history.
@MainActor
final class DocPage: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let webView: WKWebView
    /// The browser this tab is in.
    weak var browser: SessionBrowser?
    /// A Simplero Doc: the tab sits on the right of the tab row, with a page sign (▤).
    /// Decided when the tab opens, so a tab does not jump to the other side when you click on.
    var isDoc = false
    @Published var title = ""
    @Published var url: URL?
    @Published var favicon: NSImage?
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var loading = false { didSet { if loading != oldValue { browser?.loadChanged() } } }
    /// How far the page has loaded (0…1), for the bar under the toolbar.
    @Published var progress: Double = 0
    /// While the page loads: "Waiting for us.simplero.12.test…" (the line at the page's bottom left).
    var statusText: String {
        guard loading else { return "" }
        let host = (webView.url ?? url ?? pendingURL)?.host ?? ""
        return host.isEmpty ? "Loading…" : "Waiting for \(host)…"
    }
    /// A test copy: the lines it wrote to browser.log.
    static var logged: [String] = []
    /// The last "Copy page report" (for checks).
    private(set) var lastReport = ""
    /// The page is Simplero's login and the Mac is not signed in to Phone Link (so the pane
    /// cannot sign itself in): the bar offers Phone Link.
    @Published var needsPhoneLink = false
    /// A tab that came back after a restart loads when you first look at it.
    private(set) var pendingURL: URL?

    // The tab's sticky note: the session's part (its Review line for this page, or what it gave
    // with switchboard-open --note), your part, when the session wrote it, and whether it shows.
    @Published var noteAgent = "" { didSet { if noteAgent != oldValue { browser?.noteChanged() } } }
    @Published var noteYou = "" { didSet { if noteYou != oldValue { browser?.noteChanged() } } }
    @Published var noteAt: Double = 0
    @Published var noteShown = false { didSet { if noteShown != oldValue { browser?.noteChanged() } } }
    /// What you sent to the session last with ⌘↩ in your part, when, and to which session.
    @Published var noteSent = ""
    @Published var noteSentAt: Double = 0
    var noteSentTo = ""
    /// The session gave this note with switchboard-open --note: a Review line does not replace it.
    var noteFromHelper = false
    /// The link the tab opened with (before the page sent it on); its Review line is found by it.
    var openedURL: URL?
    /// Counts the looks for a Review line, so an older look stops when the link opens again.
    var reviewGen = 0

    /// The page's zoom (⌘+ ⌘− ⌘0), its own for each tab.
    @Published private(set) var zoom: CGFloat = 1
    func setZoom(_ z: CGFloat) {
        zoom = z
        webView.pageZoom = z
        browser?.changed()
    }

    // MARK: Phone (⌘⇧M)

    /// The tab shows its page as an iPhone does: 393 × 852 points (iPhone 16), with the iPhone
    /// Safari user agent, so a server that checks it sends its mobile page. The page works as if
    /// a finger uses it (TouchMode).
    @Published private(set) var phone = false
    static let phoneSize = CGSize(width: 393, height: 852)
    static let phoneAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
    /// Where the page was scrolled before the reload for the other user agent.
    private var scrollAfterLoad: Double?

    /// Phone on or off. A page that shows reloads once, so its server gets the new user agent;
    /// it scrolls back to about where it was.
    func setPhone(_ on: Bool, reload: Bool = true) {
        guard on != phone else { return }
        phone = on
        webView.customUserAgent = on ? Self.phoneAgent : nil
        browser?.noteChanged()   // the page's place changes, and the tab's choice is saved
        guard reload, webView.url != nil else { return }
        webView.evaluateJavaScript("window.scrollY") { [weak self] v, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.scrollAfterLoad = (v as? NSNumber)?.doubleValue
                self.webView.reload()
            }
        }
    }
    private var observers: [NSKeyValueObservation] = []
    private var lastSignIn: Date = .distantPast

    /// `configuration`: the one WebKit gives for a page that opens a new window (it is already
    /// set up, with the same sign-ins as the page that opened it).
    init(configuration given: WKWebViewConfiguration? = nil) {
        let config = given ?? WKWebViewConfiguration()
        if given == nil {
            config.websiteDataStore = .default()   // stays signed in between runs
            SBFrameZoom.prepare(config.userContentController)   // a zoomed Doc zooms its HTML pages too
            StyleWatch.prepare(config.userContentController)    // stylesheets that go wrong: logged, repaired once
            TouchMode.prepare(config.userContentController)     // Phone: the page works as if a finger uses it
        }
        let web = DocWebView(frame: .zero, configuration: config)
        webView = web
        super.init()
        // CEF spike: a Chrome page instead of the WKWebView (SWITCHBOARD_BROWSER_ENGINE=chrome).
        if given == nil, SessionsCEF.enabled, let c = SessionsCEF.Page(url: nil) {
            cef = c
            c.owner = self
        }
        web.owner = self
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        if #available(macOS 13.3, *) { webView.isInspectable = true }   // Develop › Web Inspector, right-click › Inspect Element
        observers = [
            webView.observe(\.title) { [weak self] w, _ in MainActor.assumeIsolated { self?.title = w.title ?? "" } },
            webView.observe(\.url) { [weak self] w, _ in MainActor.assumeIsolated { self?.urlChanged(w.url) } },
            webView.observe(\.canGoBack) { [weak self] w, _ in MainActor.assumeIsolated { self?.canGoBack = w.canGoBack } },
            webView.observe(\.canGoForward) { [weak self] w, _ in MainActor.assumeIsolated { self?.canGoForward = w.canGoForward } },
            webView.observe(\.isLoading) { [weak self] w, _ in MainActor.assumeIsolated { self?.loading = w.isLoading } },
            webView.observe(\.estimatedProgress) { [weak self] w, _ in MainActor.assumeIsolated { self?.progress = w.estimatedProgress } },
        ]
    }

    /// Counts loads, so a sign-in answer that comes back after you opened another page is dropped.
    private var generation = 0
    /// The page that waits for a sign-in (shown again when Phone Link signs in).
    private(set) var waitingFor: URL?

    // MARK: CEF spike

    /// The tab's Chrome page (SWITCHBOARD_BROWSER_ENGINE=chrome), else nil: the WKWebView shows.
    private(set) var cef: SessionsCEF.Page?
    /// The view the browser shows for this tab.
    var pageView: NSView { cef?.view ?? webView }
    /// The page's address now (the Chrome page's, else WebKit's).
    var liveURL: URL? { cef != nil ? cef?.url : webView.url }

    func cefChanged(_ p: SessionsCEF.Page) {
        if title != p.title { title = p.title }
        if let u = p.url, u != url { urlChanged(u) }
        canGoBack = p.canGoBack
        canGoForward = p.canGoForward
        loading = p.loading
        progress = p.loading ? 0.5 : 1
        browser?.changed()
    }

    func goBack() { if let cef { cef.back() } else { webView.goBack() } }
    func goForward() { if let cef { cef.forward() } else { webView.goForward() } }
    func stopLoading() { if let cef { cef.stop() } else { webView.stopLoading() } }
    func reloadPage() {
        if let cef { if cef.url == nil { loadIfPending() } else { cef.reload() }; return }
        if webView.url == nil { loadIfPending() } else { webView.reload() }
    }
    /// The tab closes: its Chrome browser closes too.
    func closeEngine() { cef?.close() }

    func load(_ url: URL) {
        if let cef {
            generation += 1
            pendingURL = nil
            self.url = url
            openedURL = openedURL ?? url
            cef.load(url)
            return
        }
        // Another page than the one that did not come: the panel goes (and the log says you left it).
        if let t = trouble, t.url != url {
            retry?.cancel()
            trouble = nil
            logTrouble(t, "you went to another page")
        }
        generation += 1
        pendingURL = nil
        self.url = url
        webView.load(URLRequest(url: url))
    }

    /// A tab that came back after a restart: its address and title, without loading it yet.
    func setPending(_ url: URL, title: String) {
        pendingURL = url
        self.url = url
        self.title = title
    }

    /// Load a tab that came back after a restart (you look at it now).
    func loadIfPending() {
        if let u = pendingURL { load(u) }
    }

    /// The tab's name: the page title, else its host.
    var name: String {
        if !title.isEmpty { return title }
        if let u = url, u.absoluteString != "about:blank" { return u.host ?? u.absoluteString }
        return "New tab"
    }

    private var iconHost = ""

    private func urlChanged(_ u: URL?) {
        guard let u else { return }
        url = u
        // Another site: its own icon (or its letter until the icon comes).
        if (u.host ?? "") != iconHost { iconHost = u.host ?? ""; favicon = Self.icons[iconHost] }
        browser?.changed()
    }

    /// Site icons, by host, while the app runs.
    private static var icons: [String: NSImage] = [:]

    /// The icon of the page: its <link rel=icon>, else /favicon.ico.
    private func fetchFavicon() {
        let host = webView.url?.host ?? ""
        guard !host.isEmpty, Self.icons[host] == nil else { return }
        let js = "(function(){var l=document.querySelector('link[rel~=\"icon\"],link[rel=\"apple-touch-icon\"]');return l?l.href:location.origin+'/favicon.ico';})()"
        webView.evaluateJavaScript(js) { [weak self] v, _ in
            MainActor.assumeIsolated {
                guard let s = v as? String, let u = URL(string: s), ["http", "https", "data"].contains(u.scheme ?? "") else { return }
                Task { @MainActor in
                    guard let (data, _) = try? await URLSession.shared.data(from: u), let img = NSImage(data: data), img.isValid else { return }
                    Self.icons[host] = img
                    if self?.webView.url?.host == host { self?.favicon = img }
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        checkLoaded()
        if let y = scrollAfterLoad, y > 0 { webView.evaluateJavaScript("window.scrollTo(0, \(y))") }
        scrollAfterLoad = nil
        fetchFavicon()
        browser?.changed()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        logFailure(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        logFailure(error)
    }

    /// A load that failed, in browser.log. Not a load that was stopped (you clicked on, -999)
    /// nor one a plug-in or a download took over: they are not failures.
    private func logFailure(_ error: Error) {
        let e = error as NSError
        // A dev page whose server does not answer: the panel, not a white page.
        let failing = (e.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? lastRequested
        if e.domain == NSURLErrorDomain, let u = failing, SessionsDocPanes.isDevHost(u), let what = Self.failureWords(e.code, u) {
            trouble(u, what, cause: "error \(e.code)")
            return
        }
        if e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled { return }
        if e.domain == "WebKitErrorDomain" && (e.code == 102 || e.code == 204) { return }   // frame load interrupted; plug-in handled load
        Self.log("\(webView.url?.absoluteString ?? "a page") did not load: \(e.localizedDescription) (\(e.domain) \(e.code))")
    }

    // MARK: A page that does not come (dev pages), and a page that crashed

    /// What went wrong, shown in a panel over the page (never a bare white page). nil: all is well.
    struct Trouble: Equatable {
        var what: String
        var since: Date
        var url: URL
        var cause: String
        var attempt = 0
        var stopped = false
        /// A slot's server: what Switchboard does about it ("Starting slot 12's server…").
        var server = ""
    }
    @Published var trouble: Trouble? { didSet { browser?.loadChanged() } }
    /// The last page this tab asked for (a failed load may not say which one).
    private var lastRequested: URL?
    private var crashes: [Date] = []
    private var retry: Task<Void, Never>?
    /// How long it tries again by itself.
    static let tryFor: TimeInterval = 120

    /// The words for a failed load of a dev page.
    static func failureWords(_ code: Int, _ u: URL) -> String? {
        let host = u.host ?? "The server"
        switch code {
        case NSURLErrorCannotConnectToHost:
            if host.hasSuffix(".internal") { return "\(host) does not answer: om01's server for this page does not run." }
            if let m = SBDevHosts.machine(ofHost: host) { return "\(host) does not answer: \(m)'s server for this page does not run." }
            return "\(host) does not answer. Its server is not running, or it is starting."
        case NSURLErrorTimedOut: return "\(host) did not answer in time."
        case NSURLErrorNetworkConnectionLost: return "\(host) closed the connection."
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return "\(host) is not found."
        case NSURLErrorNotConnectedToInternet: return "This Mac is not connected."
        case NSURLErrorBadServerResponse, NSURLErrorZeroByteResource: return "The server sent an empty page."
        default: return nil
        }
    }

    /// Something went wrong with this page: show it, and try again every 3 seconds for 2 minutes.
    func trouble(_ u: URL, _ what: String, cause: String) {
        if var t = trouble, t.url == u, !t.stopped {
            t.what = what
            t.cause = cause
            trouble = t
        } else {
            trouble = Trouble(what: what, since: Date(), url: u, cause: cause)
            startSlotServer(u)
        }
        tryAgain()
    }

    /// Every 3 seconds: does the server answer with a page? Then the page loads.
    private func tryAgain() {
        retry?.cancel()
        retry = Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self, !Task.isCancelled, var t = self.trouble, !t.stopped else { return }
                if Date().timeIntervalSince(t.since) > Self.tryFor {
                    t.stopped = true
                    self.trouble = t
                    self.logTrouble(t, "stopped trying after \(Int(Self.tryFor / 60)) minutes")
                    return
                }
                t.attempt += 1
                self.trouble = t
                if await Self.answers(t.url) {
                    self.webView.load(URLRequest(url: t.url))   // its end comes in didFinish or another failure
                    return
                }
            }
        }
    }

    /// Reload now (the panel's button): load it, and try for 2 more minutes.
    func reloadNow() {
        guard var t = trouble else { webView.reload(); return }
        if t.stopped { t.since = Date(); t.attempt = 0; t.stopped = false; trouble = t }
        crashes = []
        webView.load(URLRequest(url: t.url))
        if t.cause != "crash" { tryAgain() }
    }

    /// The page loaded: the trouble is over, unless the server sent an empty page.
    private func checkLoaded() {
        guard let u = webView.url, SessionsDocPanes.isDevHost(u) || trouble != nil else { return }
        let js = "(function(){var b=document.body;return !!b && !b.innerText.trim() && b.children.length===0 && (!document.head||document.head.children.length===0)})()"
        webView.evaluateJavaScript(js) { [weak self] v, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if v as? Bool == true, SessionsDocPanes.isDevHost(u) {
                    self.trouble(u, "The server sent an empty page.", cause: "empty page")
                    return
                }
                if let t = self.trouble {
                    self.retry?.cancel()
                    self.trouble = nil
                    self.logTrouble(t, t.cause == "crash" ? "loaded again" : "the page came back")
                }
            }
        }
    }

    /// One line in browser.log for each case: what, the host, how long, how it ended.
    private func logTrouble(_ t: Trouble, _ end: String) {
        let secs = Int(Date().timeIntervalSince(t.since))
        Self.log("\(t.url.host ?? "a page") (\(t.cause)): \(t.what) \(t.server.isEmpty ? "" : t.server + " ")"
                 + "Ended after \(secs) s, \(t.attempt) \(t.attempt == 1 ? "try" : "tries"): \(end). \(t.url.absoluteString)")
    }

    /// Does the server answer this page with something (a status below 500 and a body)?
    static func answers(_ u: URL) async -> Bool {
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        req.httpMethod = "GET"
        guard let (data, resp) = try? await URLSession(configuration: .ephemeral).data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return http.statusCode < 500 && !data.isEmpty
    }

    /// The page's process crashed: load it again once; a second crash within a minute stops.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        let now = Date()
        crashes = crashes.filter { now.timeIntervalSince($0) < 60 } + [now]
        guard let u = webView.url ?? url ?? lastRequested else { return }
        retry?.cancel()
        if crashes.count >= 2 {
            let t = Trouble(what: "This page crashed twice in a minute. It stays closed until you reload it.", since: now, url: u, cause: "crash", stopped: true)
            trouble = t
            logTrouble(t, "stopped")
            return
        }
        trouble = Trouble(what: "This page crashed. Loading it again.", since: now, url: u, cause: "crash")
        webView.load(URLRequest(url: u))
    }

    /// A slot's page (us.simplero.12.test): when that slot's Puma does not run, start it as
    /// `bin/agent-cli url` does (`simplero-slot serve 12` in ~/Simplero-12). A test copy only notes
    /// what it would run.
    private func startSlotServer(_ u: URL) {
        guard let plan = SlotServer.plan(for: u) else { return }
        let n = plan.slot
        Task.detached(priority: .utility) {
            if SlotServer.running(n) { return }
            await MainActor.run { [weak self] in self?.setServer("Starting slot \(n)'s server…") }
            let result = SBPaths.quiet ? "would run: \(plan.command) in \(plan.folder)" : SlotServer.start(plan)
            await MainActor.run { [weak self] in
                self?.setServer(result == nil ? "Slot \(n)'s server is starting." : "Slot \(n)'s server: \(result!)")
            }
        }
    }

    private func setServer(_ s: String) {
        guard var t = trouble else { return }
        t.server = s
        trouble = t
    }

    /// Copy page report (the tab's menu): the page, its user agent, each stylesheet and how it
    /// stands, the loads that failed, the last console errors and [vite] lines. On the clipboard
    /// (a test copy: its own pasteboard).
    func copyReport() {
        let page = webView.url?.absoluteString ?? url?.absoluteString ?? ""
        webView.evaluateJavaScript("window.__sbReport ? window.__sbReport() : ''") { [weak self] v, err in
            MainActor.assumeIsolated {
                var text = v as? String ?? ""
                if text.isEmpty { text = "Page: \(page)\n(No report from the page" + (err.map { ": \($0.localizedDescription)" } ?? ".") + ")" }
                self?.lastReport = text
                let pb = SBPaths.quiet ? NSPasteboard(name: NSPasteboard.Name("switchboard-check")) : .general
                pb.clearContents()
                pb.setString(text, forType: .string)
            }
        }
    }

    static func log(_ line: String) {
        if SBPaths.quiet { logged.append(line) }
        let text = "\(ISO8601DateFormatter().string(from: Date())) \(line)\n"
        SBFiles.queue.async {
            let path = SBPaths.data + "/browser.log"
            if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(Data(text.utf8)); try? h.close() }
            else { FileManager.default.createFile(atPath: path, contents: Data(text.utf8)) }
        }
    }

    /// Phone Link just signed in: the page that waited on the login page comes now.
    func signedInNow() {
        guard needsPhoneLink, let wanted = waitingFor else { return }
        needsPhoneLink = false
        lastSignIn = .distantPast
        load(wanted)
    }

    // MARK: Find on the page (⌘F)

    /// The find bar shows under the buttons.
    @Published var finding = false
    @Published var findText = ""
    /// "4 found", "Not found", or nothing while the field is empty.
    @Published var findResult = ""
    private var lastFind = ""
    /// The find fields (one in each of the session's tab windows; the page moves into the one in front).
    let findFields = NSHashTable<NSTextField>.weakObjects()
    /// The find field in the window the page is in.
    var findField: NSTextField? { findFields.allObjects.first { $0.window != nil && $0.window === webView.window } }

    /// ⌘F: the find bar opens and its field takes the keyboard, with its text selected, so you type
    /// at once (the new text replaces the old).
    func openFind() {
        finding = true
        focusFindField()
        if !findText.isEmpty { find() }
    }

    /// The field takes the keyboard by AppKit, not by SwiftUI focus (that one did not always
    /// take it from the page). The bar's field may come a moment later: try again for half a second.
    private func focusFindField(tries: Int = 15) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.finding else { return }
            guard let f = self.findField, let w = f.window else {
                if tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { self.focusFindField(tries: tries - 1) } }
                return
            }
            if !self.hasFindField(w.firstResponder) { w.makeFirstResponder(f) }
            f.currentEditor()?.selectAll(nil)
        }
    }

    /// The responder is one of the find fields (its field editor).
    func hasFindField(_ r: NSResponder?) -> Bool {
        guard let r else { return false }
        let field = (r as? NSTextView)?.delegate as AnyObject? ?? r
        return findFields.allObjects.contains { $0 === field }
    }

    func closeFind() {
        finding = false
        findResult = ""
        webView.window?.makeFirstResponder(webView)
    }

    /// The next (or previous) place the text is on the page: WebKit selects it and scrolls to it.
    func find(backwards: Bool = false) {
        let q = findText
        guard !q.isEmpty else { findResult = ""; return }
        if q != lastFind { findResult = "" }   // no count of the text before while this one is found
        lastFind = q
        let c = WKFindConfiguration()
        c.backwards = backwards
        c.caseSensitive = false
        c.wraps = true
        webView.find(q, configuration: c) { [weak self] r in
            MainActor.assumeIsolated {
                guard let self, q == self.findText else { return }
                if r.matchFound { self.countMatches(q) } else { self.findResult = "Not found" }
            }
        }
    }

    /// How many times the text is on the page (the page's visible text, any case).
    private func countMatches(_ q: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: [q]), let arg = String(data: data, encoding: .utf8) else { return }
        let js = "(function(q){q=q.toLowerCase();var t=(document.body?document.body.innerText:'').toLowerCase(),n=0,i=0;"
            + "while((i=t.indexOf(q,i))!==-1){n++;i+=q.length;}return n;})(\(arg)[0])"
        webView.evaluateJavaScript(js) { [weak self] v, _ in
            MainActor.assumeIsolated {
                guard let self, q == self.findText else { return }
                let n = (v as? NSNumber)?.intValue ?? 0
                self.findResult = n == 1 ? "1 found" : n > 1 ? "\(n) found" : "Found"
            }
        }
    }

    /// Every web page stays in this browser. A link to an app (mailto:, zoommtg:…) opens that app.
    /// Simplero's login page signs in by itself with the Mac's Phone Link sign-in, then shows
    /// the page you wanted.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if action.targetFrame?.isMainFrame == true, let u = action.request.url, ["http", "https"].contains(u.scheme ?? "") { lastRequested = u }
        if action.targetFrame?.isMainFrame != false, let url = action.request.url, SessionsDocPanes.isLoginPage(url) {
            let wanted = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "return_to" }?.value.flatMap(URL.init(string:))
            needsPhoneLink = !SBAccount.shared.signedIn
            waitingFor = wanted
            // Once a minute at most, so a sign-in Simplero refuses cannot loop.
            if let wanted, SBAccount.shared.signedIn, Date().timeIntervalSince(lastSignIn) > 60 {
                lastSignIn = Date()
                decisionHandler(.cancel)
                let gen = generation
                Task {
                    let signed = await SessionsDocPanes.signInURL(for: wanted)
                    guard gen == self.generation else { return }   // you opened another page meanwhile
                    self.load(signed ?? url)
                }
                return
            }
        } else if action.targetFrame?.isMainFrame != false {
            needsPhoneLink = false
        }
        // ⌘⇧-click on a link, or a click on a link to a page that is not a dev page or a Doc: your
        // own browser. What the page does by itself (redirects, forms, frames) stays here, and so
        // does an address you typed.
        if let url = action.request.url, Self.toSystemBrowser(action) || Self.clickedOut(action) {
            SessionsLinkOpener.openInSystemBrowser(url)
            decisionHandler(.cancel)
            return
        }
        if let url = action.request.url, let scheme = url.scheme?.lowercased(),
           !["http", "https", "about", "data", "blob", "file", "javascript"].contains(scheme) {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        // A file the page cannot show (a PDF it can; a zip it cannot) is a download.
        decisionHandler(action.shouldPerformDownload ? .download : .allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        // A dev server that is not ready (502, 503, 504): the panel says so and tries again.
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse, [502, 503, 504].contains(http.statusCode),
           let u = http.url, SessionsDocPanes.isDevHost(u) {
            decisionHandler(.cancel)
            trouble(u, "\(u.host ?? "The server") answered \(http.statusCode): its server is not ready.", cause: "status \(http.statusCode)")
            return
        }
        decisionHandler(response.canShowMIMEType || !response.isForMainFrame ? .allow : .download)
    }

    // MARK: Downloads (into ~/Downloads)

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping @MainActor (URL?) -> Void) {
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Downloads")
        // A file with the same name stays: the new one gets " 2", " 3"…
        let base = (suggestedFilename as NSString).deletingPathExtension, ext = (suggestedFilename as NSString).pathExtension
        var dest = dir.appendingPathComponent(suggestedFilename)
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        completionHandler(dest)
    }

    func downloadDidFinish(_ download: WKDownload) {}

    // MARK: New windows, and the page's own questions (alert, confirm, prompt, file upload)

    /// A link with target=_blank or window.open: a new tab next to this one.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, Self.toSystemBrowser(action) || Self.clickedOut(action) {
            SessionsLinkOpener.openInSystemBrowser(url)
            return nil
        }
        guard let browser else {
            if let url = action.request.url { webView.load(URLRequest(url: url)) }
            return nil
        }
        let page = DocPage(configuration: configuration)
        page.setPhone(phone, reload: false)   // a tab opened from a phone tab is a phone tab too
        page.isDoc = action.request.url.map(SessionsDocPanes.isDoc) ?? false
        page.url = action.request.url
        browser.add(page, after: self)
        return page.webView
    }

    /// A link you clicked (in the page, or one that opens a new tab) to a web page that is not a
    /// dev page or a Doc. A window the page's script opens (an OAuth popup) stays here.
    private static func clickedOut(_ action: WKNavigationAction) -> Bool {
        guard action.navigationType == .linkActivated, action.targetFrame?.isMainFrame != false,
              let url = action.request.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return false }
        return !SessionsDocPanes.belongsInBrowser(url)
    }

    /// A link you ⌘⇧-clicked (a web link): it goes to your own browser.
    private static func toSystemBrowser(_ action: WKNavigationAction) -> Bool {
        guard action.navigationType == .linkActivated || action.targetFrame == nil,
              action.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .shift],
              let s = action.request.url?.scheme?.lowercased() else { return false }
        return s == "http" || s == "https"
    }

    /// The page closed itself (window.close()): its tab closes.
    func webViewDidClose(_ webView: WKWebView) {
        browser?.close(self)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        let a = NSAlert()
        a.messageText = frame.request.url?.host ?? "This page says"
        a.informativeText = message
        a.addButton(withTitle: "OK")
        ask(a) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        let a = NSAlert()
        a.messageText = frame.request.url?.host ?? "This page asks"
        a.informativeText = message
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        ask(a) { completionHandler($0 == .alertFirstButtonReturn) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) {
        let a = NSAlert()
        a.messageText = frame.request.url?.host ?? "This page asks"
        a.informativeText = prompt
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = defaultText ?? ""
        a.accessoryView = field
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        ask(a) { completionHandler($0 == .alertFirstButtonReturn ? field.stringValue : nil) }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = parameters.allowsDirectories
        p.allowsMultipleSelection = parameters.allowsMultipleSelection
        if let w = webView.window {
            p.beginSheetModal(for: w) { r in MainActor.assumeIsolated { completionHandler(r == .OK ? p.urls : nil) } }
        } else {
            completionHandler(p.runModal() == .OK ? p.urls : nil)
        }
    }

    /// A question of the page: on its window when it has one.
    private func ask(_ a: NSAlert, _ done: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        if let w = webView.window {
            a.beginSheetModal(for: w) { r in MainActor.assumeIsolated { done(r) } }
        } else {
            done(a.runModal())
        }
    }
}

/// Find on the page (⌘F), under the browser's toolbar: ↩ next, ⇧↩ previous, esc closes it.
struct FindBar: View {
    @ObservedObject var page: DocPage

    var body: some View {
        HStack(spacing: 6) {
            FindField(page: page, text: page.findText)
                .onChange(of: page.findText) { _ in page.find() }
            Text(page.findResult)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .fixedSize()
            bar("chevron.up", "Previous (⇧↩)") { page.find(backwards: true) }.disabled(page.findText.isEmpty)
            bar("chevron.down", "Next (↩)") { page.find() }.disabled(page.findText.isEmpty)
            bar(nil, "Stop finding (esc)", word: "Done") { page.closeFind() }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private func bar(_ symbol: String?, _ help: String, word: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).font(.system(size: 13, weight: .semibold)) }
                if let word { Text(word).font(.system(size: 12.5, weight: .semibold)) }
            }
            .padding(.horizontal, word == nil ? 0 : 9)
            .frame(minWidth: 30, minHeight: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(PaneButtonStyle())
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The find bar's field (AppKit, so ⌘F can give it the keyboard for sure): ↩ next, ⇧↩ previous,
/// esc closes the bar.
struct FindField: NSViewRepresentable {
    let page: DocPage
    /// The text, so SwiftUI updates the field when the text changes from outside it.
    let text: String

    func makeCoordinator() -> Coordinator { Coordinator(page: page) }

    func makeNSView(context: Context) -> NSTextField {
        let f = NSTextField(string: page.findText)
        f.placeholderString = "Find on this page"
        f.bezelStyle = .roundedBezel
        f.font = .systemFont(ofSize: 13)
        f.usesSingleLineMode = true
        f.cell?.isScrollable = true
        f.cell?.wraps = false
        f.setContentHuggingPriority(.defaultLow, for: .horizontal)
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        f.delegate = context.coordinator
        page.findFields.add(f)
        return f
    }

    func updateNSView(_ f: NSTextField, context: Context) {
        context.coordinator.page = page
        page.findFields.add(f)
        if f.stringValue != text { f.stringValue = text }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var page: DocPage
        init(page: DocPage) { self.page = page }

        func controlTextDidChange(_ note: Notification) {
            guard let f = note.object as? NSTextField else { return }
            MainActor.assumeIsolated { page.findText = f.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            MainActor.assumeIsolated {
                switch selector {
                case #selector(NSResponder.insertNewline(_:)):
                    page.find(backwards: NSApp.currentEvent?.modifierFlags.contains(.shift) == true)
                    return true
                case #selector(NSResponder.cancelOperation(_:)):
                    page.closeFind()
                    return true
                default: return false
                }
            }
        }
    }
}

/// The pane's buttons: a soft rounded background that gets darker on hover and on a press.
struct PaneButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { PaneButton(configuration: configuration) }

    private struct PaneButton: View {
        let configuration: ButtonStyle.Configuration
        @Environment(\.isEnabled) private var enabled
        @State private var hover = false

        var body: some View {
            configuration.label
                .foregroundStyle(Color.primary)
                .background(RoundedRectangle(cornerRadius: 7)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.2 : hover ? 0.12 : 0.06)))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.14)))
                .opacity(enabled ? 1 : 0.35)
                .onHover { hover = $0 }
        }
    }
}

/// The pane's web view. ⌘V, ⌘C, ⌘X, ⌘A, ⌘Z go straight to the page when it has the keyboard
/// (through the menu they did not arrive, as in the sidebar).
final class DocWebView: WKWebView {
    weak var owner: DocPage?

    /// A click in the page gives it the keyboard.
    override func mouseDown(with event: NSEvent) {
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        super.mouseDown(with: event)
    }

    /// A pinch zooms a page that zooms itself (a Simplero Doc). In an app WebKit gives the page
    /// neither Safari's gesture events nor a magnification, so the pinch comes as Chrome sends
    /// it: wheel events with Ctrl, under the pointer. A page without its own zoom ignores them.
    override func magnify(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let x = Double(p.x), y = Double(isFlipped ? p.y : bounds.height - p.y)
        let delta = -Foundation.log(max(0.05, 1 + Double(event.magnification))) * 100
        let js = "const e = new WheelEvent('wheel', {deltaY: d, deltaMode: 0, ctrlKey: true, clientX: x, clientY: y, bubbles: true, cancelable: true, composed: true});"
            + " (document.elementFromPoint(x, y) || document.documentElement).dispatchEvent(e); return e.defaultPrevented"
        callAsyncJavaScript(js, arguments: ["d": delta, "x": x, "y": y], in: nil, in: .page) { _ in }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let r = window?.firstResponder as? NSView
        guard event.type == .keyDown, let r, r === self || r.isDescendant(of: self) else { return super.performKeyEquivalent(with: event) }
        // ⌘F finds on the page; ⌘G and ⇧⌘G go to the next and previous place.
        let findMods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        switch (findMods, event.charactersIgnoringModifiers?.lowercased()) {
        case (.command, "f"): owner?.openFind(); return true
        case (.command, "g"): if owner?.findText.isEmpty == false { owner?.find(); return true }
        case ([.command, .shift], "g"): if owner?.findText.isEmpty == false { owner?.find(backwards: true); return true }
        default: break
        }
        // ⌘ arrows (⇧ to select) go to the page through WebKit's own key equivalent handling
        // (super), which gives key combos to the page and knows an event WebKit sends again. A
        // keyDown from here sent that event up to the window, which handed it back here as a key
        // equivalent: a loop that ended the app (AppKit's _enumeratingSubviewsCount assertion,
        // Calvin's ⌘← in a page, 2026-11-29).
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased()
        let action: Selector?
        switch (mods, key) {
        case (.command, "v"): action = #selector(NSText.paste(_:))
        case (.command, "c"): action = #selector(NSText.copy(_:))
        case (.command, "x"): action = #selector(NSText.cut(_:))
        case (.command, "a"): action = #selector(NSText.selectAll(_:))
        case (.command, "z"): action = Selector(("undo:"))
        case ([.command, .shift], "z"): action = Selector(("redo:"))
        default: action = nil
        }
        guard let action else { return super.performKeyEquivalent(with: event) }
        return NSApp.sendAction(action, to: self, from: nil)
    }
}

extension NSView {
    /// The pane's web view this view sits in, if any (WebKit can make an inner view first responder).
    var enclosingDocWebView: DocWebView? {
        var v: NSView? = superview
        while let x = v { if let d = x as? DocWebView { return d }; v = x.superview }
        return nil
    }
}

/// Stylesheets that go wrong in a page (a dev server page without its CSS, also after it had
/// loaded). A script in each page checks every stylesheet after the page loads, when its
/// stylesheets change, and when the tab comes back into view: a stylesheet that did not load, a
/// link without a stylesheet, a stylesheet that had rules and has none now. Each problem goes
/// to browser.log with the last console errors and [vite] lines, and the stylesheet is loaded
/// again once, past the cache; whether that fixed it goes to the log too.
@MainActor
final class StyleWatch: NSObject, WKScriptMessageHandler {
    static let shared = StyleWatch()

    static func prepare(_ controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        controller.add(shared, name: "sbStyles")
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let m = message.body as? [String: Any] else { return }
        let page = m["url"] as? String ?? "a page"
        switch m["type"] as? String {
        case "problem":
            let recent = (m["recent"] as? [String] ?? []).joined(separator: " | ")
            for st in m["styles"] as? [[String: Any]] ?? [] {
                DocPage.log("\(page) stylesheet \(st["href"] as? String ?? "?"): \(st["what"] as? String ?? "?") (seen when \(m["why"] as? String ?? "?"))"
                            + (recent.isEmpty ? "" : ". Last lines: \(recent)"))
            }
        case "repair":
            let ok = m["ok"] as? Bool == true
            DocPage.log("\(page) stylesheet \(m["href"] as? String ?? "?"): loaded again past the cache: \(ok ? "fixed" : "not fixed") (\(m["what"] as? String ?? ""))")
        default:
            break
        }
    }

    static let script = #"""
    (function () {
      if (window.__sbStyles) return;
      window.__sbStyles = true;
      var post = function (m) { try { window.webkit.messageHandlers.sbStyles.postMessage(m); } catch (e) {} };
      // The last 2 minutes of console errors and warnings, page errors and [vite] lines.
      var recent = [];
      var keep = function (s) {
        var now = Date.now();
        recent.push([now, String(s).slice(0, 300)]);
        while (recent.length && (recent[0][0] < now - 120000 || recent.length > 60)) recent.shift();
      };
      var stamp = function (r) { return new Date(r[0]).toISOString().slice(11, 19) + ' ' + r[1]; };
      var wrap = function (name, all) {
        var orig = console[name];
        if (!orig) return;
        console[name] = function () {
          try {
            var text = [].slice.call(arguments).map(function (a) { return typeof a === 'string' ? a : (a && a.message) || String(a); }).join(' ');
            if (all || /^\[vite\]/.test(text)) keep(name + ': ' + text);
          } catch (e) {}
          return orig.apply(this, arguments);
        };
      };
      wrap('error', true); wrap('warn', true); wrap('log', false); wrap('info', false); wrap('debug', false);
      var failed = {};
      var soon;
      addEventListener('error', function (e) {
        var t = e.target;
        if (t && t.tagName === 'LINK') { failed[t.href] = true; keep('stylesheet did not load: ' + t.href); soon('a stylesheet did not load'); }
        else if (e.message) keep('error: ' + e.message + (e.filename ? ' (' + e.filename + ':' + e.lineno + ')' : ''));
      }, true);
      addEventListener('load', function (e) { var t = e.target; if (t && t.tagName === 'LINK') { delete failed[t.href]; t.__sbLoaded = true; } }, true);
      addEventListener('unhandledrejection', function (e) { var r = e.reason; keep('unhandled: ' + ((r && r.message) || r)); });
      var count = function (s) { try { return s.cssRules.length; } catch (e) { return -1; } };
      // A stylesheet by its address without the query (Vite adds ?t= when it updates one).
      var keyOf = function (href) { return String(href).split('?')[0]; };
      var had = {}, repaired = {};
      var links = function () {
        return [].slice.call(document.querySelectorAll('link[rel~="stylesheet"]')).filter(function (l) { return !l.disabled && l.href; });
      };
      var check = function (why) {
        var probs = [];
        links().forEach(function (l) {
          var key = keyOf(l.href);
          if (!l.__sbAt) l.__sbAt = Date.now();
          if (failed[l.href]) { probs.push([l, 'its load failed']); return; }
          if (!l.sheet) {
            var s = Math.round((Date.now() - l.__sbAt) / 1000);
            if (l.__sbLoaded || s > 10) probs.push([l, l.__sbLoaded ? 'it loaded but has no stylesheet' : 'no stylesheet after ' + s + ' s']);
            return;
          }
          var n = count(l.sheet);
          if (n === 0 && (had[key] || 0) > 0) probs.push([l, '0 rules (it had ' + had[key] + ')']);
          if (n > (had[key] || 0)) had[key] = n;
        });
        [].slice.call(document.querySelectorAll('style')).forEach(function (st, i) {
          var key = 'style ' + (st.getAttribute('data-vite-dev-id') || i);
          var n = st.sheet ? count(st.sheet) : 0;
          if (n === 0 && (had[key] || 0) > 0) probs.push([st, '0 rules (it had ' + had[key] + ')', key]);
          if (n > (had[key] || 0)) had[key] = n;
        });
        if (!probs.length) return;
        post({ type: 'problem', why: why, url: location.href, recent: recent.slice(-6).map(stamp),
               styles: probs.map(function (p) { return { href: p[2] || p[0].href, what: p[1] }; }) });
        probs.forEach(function (p) { if (p[0].tagName === 'LINK') repair(p[0]); });
      };
      // One repair for each stylesheet address: load it again past the cache (a new link).
      var repair = function (l) {
        var key = l.href.replace(/[?&]sb_refetch=\d+/, '');
        if (repaired[key]) return;
        repaired[key] = true;
        var c = l.cloneNode(true);
        var href = l.href.replace(/[?&]sb_refetch=\d+/, '');
        c.href = href + (href.indexOf('?') < 0 ? '?' : '&') + 'sb_refetch=' + Date.now();
        var done = function (ok, what) {
          post({ type: 'repair', url: location.href, href: href, ok: ok, what: what });
          if (ok && l.parentNode) l.parentNode.removeChild(l);
        };
        c.addEventListener('load', function () {
          var n = c.sheet ? count(c.sheet) : 0;
          done(!!c.sheet && n !== 0, !c.sheet ? 'loaded again, still no stylesheet' : n < 0 ? 'loaded again' : 'loaded again with ' + n + ' rules');
        }, { once: true });
        c.addEventListener('error', function () { done(false, 'the new load failed too'); }, { once: true });
        if (l.parentNode) l.parentNode.insertBefore(c, l.nextSibling); else document.head.appendChild(c);
      };
      var timer = null;
      soon = function (why) { clearTimeout(timer); timer = setTimeout(function () { check(why); }, 1500); };
      var watch = function () {
        links().forEach(function (l) { if (!l.__sbAt) l.__sbAt = Date.now(); });
        new MutationObserver(function () { soon('the stylesheets changed'); })
          .observe(document.head || document.documentElement, { childList: true, subtree: true, characterData: true, attributes: true, attributeFilter: ['href', 'disabled', 'media'] });
      };
      if (document.readyState === 'complete') { watch(); soon('the page loaded'); }
      else addEventListener('load', function () { watch(); soon('the page loaded'); });
      document.addEventListener('visibilitychange', function () { if (document.visibilityState === 'visible') soon('the tab came back into view'); });
      addEventListener('pageshow', function (e) { if (e.persisted) soon('the page came back (back or forward)'); });
      // Copy page report (the tab's menu).
      window.__sbReport = function () {
        var out = ['Page: ' + location.href, 'User agent: ' + navigator.userAgent, 'Time: ' + new Date().toISOString(), '', 'Stylesheets:'];
        links().forEach(function (l) {
          var n = l.sheet ? count(l.sheet) : null;
          out.push('- ' + l.href + ': ' + (failed[l.href] ? 'load failed' : n === null ? 'no stylesheet' : n < 0 ? 'loaded (another site: its rules cannot be read)' : n + ' rules'));
        });
        [].slice.call(document.querySelectorAll('style')).forEach(function (st, i) {
          out.push('- <style> ' + (st.getAttribute('data-vite-dev-id') || i) + ': ' + (st.sheet ? count(st.sheet) : 0) + ' rules');
        });
        var bad = performance.getEntriesByType('resource').filter(function (r) {
          return r.responseStatus >= 400 || (r.responseStatus === 0 && r.name.indexOf(location.origin) === 0 && r.transferSize === 0 && r.decodedBodySize === 0);
        });
        out.push('', 'Resources that failed (' + bad.length + '):');
        bad.slice(0, 40).forEach(function (r) { out.push('- ' + r.name + ' (status ' + r.responseStatus + ', ' + r.transferSize + ' bytes, ' + Math.round(r.duration) + ' ms)'); });
        out.push('', 'Console errors and [vite] lines, last 2 minutes:');
        recent.forEach(function (r) { out.push(stamp(r)); });
        return out.join('\n');
      };
    })();
    """#
}

/// The dev server of a Simplero slot (~/Simplero-N, pages at *.simplero.N.test, *.simplerosites.N.test).
enum SlotServer {
    struct Plan { let slot: Int; let folder: String; let command: String }

    /// The slot of a page, and how its server starts.
    static func plan(for u: URL) -> Plan? {
        guard let host = u.host?.lowercased(), host.hasSuffix(".test") else { return nil }
        let parts = host.split(separator: ".")
        guard parts.count >= 3, let n = Int(parts[parts.count - 2]), n > 0 else { return nil }
        return Plan(slot: n, folder: "~/Simplero-\(n)", command: "simplero-slot serve \(n)")
    }

    /// The slot's Puma runs: puma-dev starts it with ~/.puma-dev/N/tmp/puma-dev-… in its command
    /// (as `simplero-slot list` looks for it).
    static func running(_ n: Int) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "command="]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).contains("/.puma-dev/\(n)/tmp/puma-dev-")
    }

    /// Start it. nil when it started; else what went wrong.
    static func start(_ plan: Plan) -> String? {
        let folder = SBPaths.expand(plan.folder)
        guard FileManager.default.fileExists(atPath: folder) else { return "\(plan.folder) is not there" }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", plan.command]
        p.currentDirectoryURL = URL(fileURLWithPath: folder)
        let err = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = err
        guard (try? p.run()) != nil else { return "\(plan.command) did not run" }
        let data = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        if p.terminationStatus == 0 { return nil }
        let msg = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return msg.isEmpty ? "\(plan.command) failed" : String(msg.suffix(200))
    }
}
