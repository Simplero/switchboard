import AppKit
import SwiftUI

/// One quit at a time, and a small window that says what the quit does.
///
/// Every way to quit or restart comes here: ⌘Q (the Quit menu item, or the `quit` key binding
/// when the item is off), the dock's Quit, AppleScript's quit, the API's quit, and Restart to
/// update. Once one has started, another request does nothing: no second question, no second
/// handoff, no second relaunch, no second terminate. The Quit menu item and the Update button
/// show as off while it runs.
///
/// Why: Calvin clicked Restart now three times while a quit was stuck. Each click handed the
/// terminals to a new holder and started another relaunch, and six sessions were lost
/// (2026-12-01: "if I click quit multiple times That it doesn't cause harm … If I already
/// clicked it once, it won't let me do it again. And there's maybe … a little window with,
/// like, here's what's happening").
@MainActor
final class SessionsQuit: ObservableObject {
    static let shared = SessionsQuit()

    enum Phase: String {
        case idle
        /// A question is up (Restart to update?, Quit with running programs?).
        case asking
        /// Decided: it quits (or restarts) now.
        case quitting
    }

    enum StepState: String {
        case waiting, running, done, skipped, failed
    }

    struct Step: Identifiable {
        let id: String
        var text: String
        var state: StepState = .waiting
        /// A second line: why it failed, what happens next, the countdown.
        var detail: String?
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var restart = false
    @Published private(set) var steps: [Step] = []
    /// After a failure that stops the quit: what happens now (the window keeps it until closed).
    @Published private(set) var outcome: String?

    /// A quit or restart has started: requests do nothing, the menu item and button are off.
    var busy: Bool { phase != .idle }

    /// applicationShouldTerminate runs for this quit now (AppKit's terminate is in progress).
    private var inTerminate = false
    /// The restart itself calls NSApp.terminate (not a second request).
    private var ownTerminate = false
    private var startedAt = Date()
    private var showTimer: Timer?
    private var tickTimer: Timer?
    private var window: NSWindow?

    /// Requests that were ignored because a quit ran (for checks).
    private(set) var ignored = 0

    private init() {}

    // MARK: Requests

    /// Quit (⌘Q, the menu, the dock, AppleScript, the API). `skipQuestions`: no "Quit
    /// Switchboard?" question (the API, as an update does).
    func request(skipQuestions: Bool = false, why: String) {
        guard !busy else { ignore(why); return }
        if skipQuestions { SessionsVersion.quittingForUpdate = true }
        NSApp.terminate(nil)
    }

    /// From code that may run off the main thread (Ghostty's `quit` action).
    nonisolated static func requestFromAnyThread(why: String) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { SessionsQuit.shared.request(why: why) }
        } else {
            DispatchQueue.main.async { SessionsQuit.shared.request(why: why) }
        }
    }

    private func ignore(_ why: String) {
        ignored += 1
        log("Ignored \(why): a \(restart ? "restart" : "quit") runs (\(phase.rawValue))")
    }

    // MARK: Restart to update

    /// Restart to update starts: false (and nothing happens) when a quit already runs.
    func beginRestart(why: String) -> Bool {
        guard !busy else { ignore(why); return false }
        closeWindow()   // a failure from an earlier try
        phase = .asking
        restart = true
        log("Restart starts (\(why))")
        return true
    }

    /// The restart's question was answered "Later", or a step failed before anything changed.
    func restartStopped() {
        guard restart, !inTerminate else { return }
        reset()
    }

    /// The restart was confirmed: show its steps.
    func restartConfirmed(handoff: Bool, open: Int, build: Int) {
        phase = .quitting
        steps = [
            Step(id: "save", text: "Save the list of open sessions"),
            Step(id: "handoff", text: handoff ? "Hand the terminals to the helper" : "Close the terminals"),
            Step(id: "chrome", text: "Close the Chrome pages"),
            Step(id: "quit", text: "Quit"),
            Step(id: "next", text: handoff ? "Then b\(build) opens and takes the terminals back"
                                           : "Then b\(build) opens and reopens the \(open == 1 ? "session" : "sessions")"),
        ]
        startWindowClock()
    }

    /// The restart calls NSApp.terminate itself (the one terminate of this quit).
    func terminateForRestart() {
        ownTerminate = true
        NSApp.terminate(nil)
        ownTerminate = false
    }

    // MARK: AppKit's terminate (AppDelegate.applicationShouldTerminate)

    /// AppKit asks whether to quit. False: a quit already runs, answer `.terminateCancel` (the quit
    /// that runs goes on).
    func enterTerminate() -> Bool {
        if inTerminate { ignore("a second terminate"); return false }
        switch phase {
        case .asking: ignore("terminate while a question is up"); return false
        case .quitting where restart && !ownTerminate: ignore("terminate while the restart prepares"); return false
        default: break
        }
        inTerminate = true
        if phase == .idle {
            closeWindow()
            phase = .asking
            restart = false
        }
        return true
    }

    /// The quit was decided (no question, or the question said quit): close the Chrome pages,
    /// then quit. Returns what applicationShouldTerminate answers. `later`: it already answered
    /// `.terminateLater` (a question ran), so this replies when done.
    @discardableResult
    func proceed(later: Bool = false) -> NSApplication.TerminateReply {
        if phase != .quitting || steps.isEmpty {
            phase = .quitting
            steps = [Step(id: "chrome", text: "Close the Chrome pages"), Step(id: "quit", text: "Quit")]
            startWindowClock()
        }
        // Whatever happens next, the process ends within 5 s (SessionsCEF.armQuitDeadline).
        SessionsCEF.armQuitDeadline()
        let pages = SessionsCEF.started ? SessionsCEF.browserCount : 0
        guard pages > 0 else {
            set("chrome", .skipped, detail: "No Chrome pages are open.")
            set("quit", .running)
            if later { NSApp.reply(toApplicationShouldTerminate: true) }
            return .terminateNow
        }
        set("chrome", .running)
        tick()
        SessionsCEF.closeAllForQuit { [weak self] in
            guard let self else { return }
            let left = SessionsCEF.browserCount
            if left > 0 {
                self.set("chrome", .failed, detail: "\(left) \(left == 1 ? "page did" : "pages did") not close in time. Switchboard quits anyway.")
            } else {
                self.set("chrome", .done, detail: nil)
            }
            self.set("quit", .running)
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// The question said do not quit: nothing quits, all is as before.
    func cancel(reply: Bool) {
        if reply { NSApp.reply(toApplicationShouldTerminate: false) }
        log("Quit canceled")
        reset()
    }

    private func reset() {
        inTerminate = false
        phase = .idle
        restart = false
        steps = []
        outcome = nil
        stopClock()
        window?.orderOut(nil)
        window = nil
        SessionsVersion.quittingForUpdate = false
    }

    // MARK: Steps

    func set(_ id: String, _ state: StepState, text: String? = nil, detail: String? = nil) {
        guard let i = steps.firstIndex(where: { $0.id == id }) else { return }
        steps[i].state = state
        if let text { steps[i].text = text }
        steps[i].detail = detail
        log("\(steps[i].text): \(state.rawValue)\(detail.map { " (\($0))" } ?? "")")
    }

    /// A step failed and the restart stops: say so; the window stays until it is closed.
    func failed(_ id: String, why: String, next: String) {
        set(id, .failed, detail: why)
        for i in steps.indices where steps[i].state == .waiting { steps[i].state = .skipped }
        outcome = next
        log("Stopped: \(next)")
        inTerminate = false
        phase = .idle
        restart = false
        SessionsVersion.quittingForUpdate = false
        stopClock()
        // A failure says what happens next even when it came fast.
        showWindow()
    }

    // MARK: The window

    /// The window opens 0.5 s after the quit starts (a fast quit shows nothing). Timers run in
    /// the common modes: AppKit's terminate runs its own loop (NSModalPanelRunLoopMode).
    private func startWindowClock() {
        startedAt = Date()
        stopClock()
        let show = Timer(timeInterval: 0.5, repeats: false) { _ in
            MainActor.assumeIsolated { SessionsQuit.shared.showWindow() }
        }
        RunLoop.main.add(show, forMode: .common)
        showTimer = show
        let tick = Timer(timeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated { SessionsQuit.shared.tick() }
        }
        RunLoop.main.add(tick, forMode: .common)
        tickTimer = tick
    }

    private func stopClock() {
        showTimer?.invalidate(); showTimer = nil
        tickTimer?.invalidate(); tickTimer = nil
    }

    /// The Chrome step's count and the countdown to the 5 s deadline.
    private func tick() {
        guard let i = steps.firstIndex(where: { $0.id == "chrome" }), steps[i].state == .running else { return }
        let left = SessionsCEF.browserCount
        let text = "Close the Chrome pages (\(left) left)"
        var detail: String?
        if let at = SessionsCEF.quitDeadlineAt {
            let s = max(0, Int(ceil(at.timeIntervalSinceNow)))
            detail = "Quits anyway in \(s) s."
        }
        if steps[i].text != text { steps[i].text = text }
        if steps[i].detail != detail { steps[i].detail = detail }
    }

    func showWindow() {
        guard window == nil, !steps.isEmpty else { return }
        let w = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 200),
                        styleMask: [.titled, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = restart ? "Restarting Switchboard" : "Quitting Switchboard"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.isFloatingPanel = true
        w.level = .floating
        w.hidesOnDeactivate = false
        w.isMovableByWindowBackground = true
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: SessionsQuitView(model: self))
        // No band for the (hidden) title bar: the lines start at the top.
        if #available(macOS 14.0, *) { host.safeAreaRegions = [] }
        w.contentView = host
        w.setContentSize(host.fittingSize)
        // Centered on the window in front (or the screen).
        if let main = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.windowController is BaseTerminalController }) {
            let f = main.frame, s = w.frame.size
            w.setFrameOrigin(NSPoint(x: f.midX - s.width / 2, y: f.midY - s.height / 2 + f.height / 6))
        } else {
            w.center()
        }
        w.orderFrontRegardless()
        window = w
        log("Status window shown after \(Int(Date().timeIntervalSince(startedAt) * 1000)) ms")
    }

    /// The window's Close button (only after a failure stopped the quit).
    func closeWindow() {
        window?.orderOut(nil)
        window = nil
        steps = []
        outcome = nil
    }

    /// The window's size follows its lines.
    fileprivate func fit() {
        guard let w = window, let v = w.contentView else { return }
        let size = v.fittingSize
        guard abs(size.height - w.frame.height) > 0.5 else { return }
        var f = w.frame
        f.origin.y += f.height - size.height
        f.size = size
        w.setFrame(f, display: true)
    }

    // MARK: For checks

    var windowForChecks: NSWindow? { window }

    var json: [String: Any] {
        ["phase": phase.rawValue, "restart": restart, "ignored": ignored, "window": window?.isVisible == true,
         "window_number": window?.windowNumber ?? 0,
         "outcome": outcome ?? NSNull(),
         "steps": steps.map { ["id": $0.id, "text": $0.text, "state": $0.state.rawValue, "detail": $0.detail as Any? ?? NSNull()] as [String: Any] }]
    }

    /// For checks and pictures: show the window with these steps, without quitting.
    func preview(restart: Bool, steps: [Step], outcome: String?, dark: Bool?) {
        guard phase == .idle else { return }
        closeWindow()
        self.restart = restart
        self.steps = steps
        self.outcome = outcome
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }   // a QA copy starts hidden
        showWindow()
        if let dark { window?.appearance = NSAppearance(named: dark ? .darkAqua : .aqua) }
    }

    func endPreview() {
        guard phase == .idle else { return }
        closeWindow()
        restart = false
    }

    /// What the quit did, with times: `quit.log` in the data folder.
    private func log(_ text: String) {
        SBCrash.crumb("quit: " + text)
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(text)\n"
        let path = SBPaths.data + "/quit.log"
        if let h = FileHandle(forWritingAtPath: path) {
            h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
        } else {
            FileManager.default.createFile(atPath: path, contents: Data(line.utf8))
        }
    }
}

/// The quit's window: a title, one line per step (a symbol and a word for its state, never
/// color alone), and what happens next after a failure.
struct SessionsQuitView: View {
    @ObservedObject var model: SessionsQuit

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.restart ? "Switchboard restarts" : "Switchboard quits")
                        .font(.system(size: 13, weight: .semibold))
                    Text(model.outcome == nil ? "Wait. Do not click again." : "The restart stopped.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(model.steps) { step in StepRow(step: step) }
            }
            if let outcome = model.outcome {
                Text(outcome).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Close") { model.closeWindow() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 16)
        .frame(width: 380, alignment: .leading)
        .onChange(of: model.steps.map { "\($0.text)|\($0.state.rawValue)|\($0.detail ?? "")" }.joined()) { _ in
            DispatchQueue.main.async { model.fit() }
        }
        .onChange(of: model.outcome) { _ in DispatchQueue.main.async { model.fit() } }
    }

    private struct StepRow: View {
        let step: SessionsQuit.Step

        var body: some View {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                symbol.frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(step.text)
                        .font(.system(size: 12, weight: step.state == .running ? .semibold : .regular))
                        .foregroundStyle(step.state == .waiting || step.state == .skipped ? .secondary : .primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let d = step.detail {
                        Text(d).font(.system(size: 11)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                Text(word).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            }
        }

        private var word: String {
            switch step.state {
            case .waiting: "Waiting"
            case .running: "In progress"
            case .done: "Done"
            case .skipped: "Skipped"
            case .failed: "Failed"
            }
        }

        @ViewBuilder private var symbol: some View {
            switch step.state {
            case .waiting: Image(systemName: "circle").foregroundStyle(.secondary)
            case .running: ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 14, height: 14)
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .skipped: Image(systemName: "minus.circle").foregroundStyle(.secondary)
            case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
    }
}
