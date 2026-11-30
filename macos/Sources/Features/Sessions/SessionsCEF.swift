import AppKit
import Foundation

// CEF spike (step 1): with SWITCHBOARD_BROWSER_ENGINE=chrome, a new web tab of the session browser
// is a Chromium (CEF) view instead of a WKWebView, in the same place in the layout. Only loading a
// page, back, forward, reload, stop and the address bar work; the rest stays WebKit-only.
//
// The CEF code is libsbcef.dylib in Contents/Frameworks (macos/cef-spike), opened here with dlopen,
// so the app links nothing of CEF and the engine costs nothing when it is off.

@MainActor
enum SessionsCEF {
    static let enabled: Bool = ProcessInfo.processInfo.environment["SWITCHBOARD_BROWSER_ENGINE"] == "chrome"

    private typealias EventCB = @convention(c) (UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?, Int32) -> Void
    private typealias ResultCB = @convention(c) (UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?) -> Void
    private typealias StartFn = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    private typealias NewFn = @convention(c) (UnsafePointer<CChar>?, EventCB?, UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    private typealias LoadFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void
    private typealias CmdFn = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Void
    private typealias StateFn = @convention(c) (UnsafeMutableRawPointer?) -> Int32
    private typealias DevToolsFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, ResultCB?, UnsafeMutableRawPointer?) -> Int32
    private typealias VoidFn = @convention(c) () -> Void
    private typealias EventsFn = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>?

    private static var handle: UnsafeMutableRawPointer?
    private static var fStart: StartFn?
    private static var fNew: NewFn?
    private static var fLoad: LoadFn?
    private static var fCmd: CmdFn?
    private static var fState: StateFn?
    private static var fDevTools: DevToolsFn?
    private static var fShutdown: VoidFn?
    private static var fEvents: EventsFn?
    private static var fCount: (@convention(c) () -> Int32)?
    /// How many Chrome browsers live now (for checks).
    static var browserCount: Int { Int(fCount?() ?? 0) }

    private static var menuObserver: Any?
    /// The menu that tracks now (for checks), and when it opened.
    weak static var trackingMenu: NSMenu?
    static var menuOpenedAt: Date?

    /// CEF runs (started at the first Chrome tab).
    private(set) static var started = false
    /// How long CefInitialize took, and when it ran (for the spike's numbers).
    private(set) static var startSeconds: Double = 0
    static var problem: String?

    private static func sym<T>(_ name: String, _ type: T.Type) -> T? {
        guard let handle, let p = dlsym(handle, name) else { return nil }
        return unsafeBitCast(p, to: type)
    }

    /// Load the dylib and start CEF, once. false: it could not (problem says why).
    static func start() -> Bool {
        if started { return true }
        if problem != nil { return false }
        let path = (Bundle.main.privateFrameworksPath ?? "") + "/libsbcef.dylib"
        guard let h = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            problem = "dlopen \(path): \(String(cString: dlerror()))"
            return false
        }
        handle = h
        fStart = sym("sbcef_start", StartFn.self)
        fNew = sym("sbcef_view_new", NewFn.self)
        fLoad = sym("sbcef_view_load", LoadFn.self)
        fCmd = sym("sbcef_view_cmd", CmdFn.self)
        fState = sym("sbcef_view_state", StateFn.self)
        fDevTools = sym("sbcef_view_devtools", DevToolsFn.self)
        fShutdown = sym("sbcef_shutdown", VoidFn.self)
        fEvents = sym("sbcef_view_events", EventsFn.self)
        fCount = sym("sbcef_browser_count", (@convention(c) () -> Int32).self)
        guard let fStart else { problem = "no sbcef_start"; return false }
        let root = SBPaths.data + "/cef"
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        // A keychain prompt ("Chromium Safe Storage") on every new profile: the mock keychain.
        var switches = ["use-mock-keychain"]
        // An unpacked extension to try (the 1Password check).
        if let ext = ProcessInfo.processInfo.environment["SWITCHBOARD_CEF_EXTENSION"], !ext.isEmpty {
            switches.append("load-extension=\(ext)")
            switches.append("disable-features=DisableLoadExtensionCommandLineSwitch")
        }
        // More Chromium switches, for checks ("a,b=c").
        if let more = ProcessInfo.processInfo.environment["SWITCHBOARD_CEF_SWITCHES"], !more.isEmpty {
            switches += more.split(separator: ",").map(String.init)
        }
        if let port = ProcessInfo.processInfo.environment["SWITCHBOARD_CEF_DEBUG_PORT"], !port.isEmpty {
            switches.append("remote-debugging-port=\(port)")
            switches.append("remote-allow-origins=*")
        }
        // For checks: the menu that tracks now (Chromium's context menu), so esc can close it.
        menuObserver = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            MainActor.assumeIsolated { trackingMenu = note.object as? NSMenu; menuOpenedAt = Date() }
        }
        let t0 = Date()
        let ok = fStart(root, switches.joined(separator: "\n")) == 1
        startSeconds = Date().timeIntervalSince(t0)
        if !ok { problem = "sbcef_start failed (see \(root)/cef.log)"; return false }
        started = true
        return true
    }

    static func shutdown() {
        guard started else { return }
        fShutdown?()
        started = false
    }

    // MARK: One Chrome view

    /// The Chrome page of one tab: its NSView and what CEF said last.
    @MainActor final class Page {
        let view: NSView
        private let raw: UnsafeMutableRawPointer
        weak var owner: DocPage?
        var url: URL?
        var title = ""
        var loading = false
        var canGoBack = false
        var canGoForward = false
        var crashes: [String] = []
        var errors: [String] = []
        /// When the view was made and when its first page finished loading (the spike's start time).
        let made = Date()
        var firstLoaded: Date?
        var createdAt: Date?

        init?(url: URL?) {
            guard SessionsCEF.start(), let fNew = SessionsCEF.fNew else { return nil }
            let box = Unmanaged<PageBox>.passRetained(PageBox())
            guard let p = fNew(url?.absoluteString ?? "about:blank", SessionsCEF.onEvent, box.toOpaque()) else { box.release(); return nil }
            raw = p
            view = Unmanaged<NSView>.fromOpaque(p).takeRetainedValue()
            box.takeUnretainedValue().page = self
        }

        func load(_ url: URL) { SessionsCEF.fLoad?(raw, url.absoluteString) }
        func back() { SessionsCEF.fCmd?(raw, 0) }
        func forward() { SessionsCEF.fCmd?(raw, 1) }
        func reload() { SessionsCEF.fCmd?(raw, 2) }
        func stop() { SessionsCEF.fCmd?(raw, 3) }
        func showDevTools() { SessionsCEF.fCmd?(raw, 4) }
        func closeDevTools() { SessionsCEF.fCmd?(raw, 5) }
        func close() { SessionsCEF.fCmd?(raw, 7) }
        func focus() { SessionsCEF.fCmd?(raw, 8) }
        var state: Int32 { SessionsCEF.fState?(raw) ?? 0 }
        /// DevTools events since the last call (JSON objects).
        func takeEvents() -> [Any] {
            guard let p = SessionsCEF.fEvents?(raw) else { return [] }
            defer { free(p) }
            return String(cString: p).split(separator: "\n").map { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) ?? String($0) }
        }

        /// A DevTools protocol method on the page; done gets the result JSON (nil: it failed).
        func devtools(_ method: String, _ params: [String: Any]? = nil, done: @escaping @MainActor (Bool, String) -> Void) {
            let json = params.flatMap { try? JSONSerialization.data(withJSONObject: $0) }.flatMap { String(data: $0, encoding: .utf8) }
            let box = Unmanaged.passRetained(ResultBox(done))
            let id = SessionsCEF.fDevTools?(raw, method, json, SessionsCEF.onResult, box.toOpaque()) ?? 0
            if id == 0 { box.release(); done(false, "not sent (no browser yet?)") }
        }

        fileprivate func event(_ ev: Int32, _ text: String, _ flags: Int32) {
            switch ev {
            case 1: url = URL(string: text)
            case 2: title = text
            case 3:
                loading = flags & 1 != 0
                canGoBack = flags & 2 != 0
                canGoForward = flags & 4 != 0
                if !loading, firstLoaded == nil, url?.absoluteString != "about:blank" { firstLoaded = Date() }
            case 4: errors.append(text)
            case 5: crashes.append("status \(flags) \(text)")
            case 6: createdAt = Date()
            default: break
            }
            owner?.cefChanged(self)
        }
    }

    private final class PageBox { weak var page: Page? }
    private final class ResultBox {
        let done: @MainActor (Bool, String) -> Void
        init(_ d: @escaping @MainActor (Bool, String) -> Void) { done = d }
    }

    private static let onEvent: EventCB = { ctx, ev, text, flags in
        guard let ctx else { return }
        let s = text.map { String(cString: $0) } ?? ""
        MainActor.assumeIsolated {
            Unmanaged<PageBox>.fromOpaque(ctx).takeUnretainedValue().page?.event(ev, s, flags)
        }
    }

    private static let onResult: ResultCB = { ctx, ok, json in
        guard let ctx else { return }
        let s = json.map { String(cString: $0) } ?? ""
        MainActor.assumeIsolated {
            Unmanaged<ResultBox>.fromOpaque(ctx).takeRetainedValue().done(ok != 0, s)
        }
    }
}
