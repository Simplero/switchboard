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
    @Published var loading = false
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
    /// The session gave this note with switchboard-open --note: a Review line does not replace it.
    var noteFromHelper = false
    /// The link the tab opened with (before the page sent it on); its Review line is found by it.
    var openedURL: URL?
    /// Counts the looks for a Review line, so an older look stops when the link opens again.
    var reviewGen = 0

    // MARK: Phone (⌘⇧M)

    /// The tab shows its page as an iPhone does: 393 × 852 points (iPhone 16), with the iPhone
    /// Safari user agent, so a server that checks it sends its mobile page.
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
        }
        let web = DocWebView(frame: .zero, configuration: config)
        webView = web
        super.init()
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
        ]
    }

    /// Counts loads, so a sign-in answer that comes back after you opened another page is dropped.
    private var generation = 0
    /// The page that waits for a sign-in (shown again when Phone Link signs in).
    private(set) var waitingFor: URL?

    func load(_ url: URL) {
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
        if let y = scrollAfterLoad, y > 0 { webView.evaluateJavaScript("window.scrollTo(0, \(y))") }
        scrollAfterLoad = nil
        fetchFavicon()
        browser?.changed()
        noteMissingStyles()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Self.log("\(webView.url?.absoluteString ?? "a page") did not load: \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Self.log("\(webView.url?.absoluteString ?? "a page") did not load: \(error.localizedDescription)")
    }

    /// A page that loaded with stylesheets that did not apply (a dev server page without its
    /// CSS was seen once, and could not be made again): which ones, and how their loads ended,
    /// in browser.log in Switchboard's data folder.
    private func noteMissingStyles() {
        let js = "(function(){var l=[].slice.call(document.querySelectorAll('link[rel~=\"stylesheet\"]')).filter(function(x){return !x.sheet&&!x.disabled});"
            + "if(!l.length)return '';var r=performance.getEntriesByType('resource');"
            + "return l.map(function(x){var e=r.filter(function(y){return y.name===x.href})[0];"
            + "return x.href+(e?' (status '+e.responseStatus+', '+e.transferSize+' bytes, '+Math.round(e.duration)+' ms)':' (no request)')}).join('; ')})()"
        let page = webView.url?.absoluteString ?? ""
        webView.evaluateJavaScript(js) { v, _ in
            guard let s = v as? String, !s.isEmpty else { return }
            MainActor.assumeIsolated { Self.log("\(page) loaded without these stylesheets: \(s)") }
        }
    }

    static func log(_ line: String) {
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
        // ⌘⇧-click on a link: your own browser. (⌘-click: a new tab here.)
        if let url = action.request.url, Self.toSystemBrowser(action) {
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
        if let url = action.request.url, Self.toSystemBrowser(action) {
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
        // ⌘ arrows (⇧ to select) move in the page's text or scroll it.
        if event.modifierFlags.contains(.command), (123...126).contains(event.keyCode) {
            keyDown(with: event)
            return true
        }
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
