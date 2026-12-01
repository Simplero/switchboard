import AppKit
import SwiftUI

/// Which build of Ghostty Sessions is running, and whether a newer one is installed.
///
/// install-sessions-app.sh writes `SessionsBuild` (commit count) and
/// `SessionsCommit` into the installed app's Info.plist. The running app keeps
/// the values it started with; it re-reads the Info.plist on disk every few
/// seconds, so a newer install shows an "Update" button.
@MainActor
final class SessionsVersion: ObservableObject {
    static let shared = SessionsVersion()

    let runningBuild: Int
    let runningCommit: String
    @Published var installedBuild: Int
    @Published var installedCommit: String

    private var timer: Timer?
    /// Set while restarting for an update: quit without the "quit Ghostty?" question.
    static var quittingForUpdate = false

    var updateAvailable: Bool { installedBuild > runningBuild }
    var label: String { "Switchboard b\(runningBuild)" }

    private init() {
        let info = Bundle.main.infoDictionary ?? [:]
        runningBuild = Int(info["SessionsBuild"] as? String ?? "") ?? 0
        runningCommit = info["SessionsCommit"] as? String ?? ""
        installedBuild = runningBuild
        installedCommit = runningCommit
    }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
    }

    private func check() {
        let plist = Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let dict = NSDictionary(contentsOf: plist) else { return }
        let b = Int(dict["SessionsBuild"] as? String ?? "") ?? 0
        let c = dict["SessionsCommit"] as? String ?? ""
        if b != installedBuild { installedBuild = b }
        if c != installedCommit { installedCommit = c }
    }

    /// Quit and start the newly installed build. The sessions open now reopen after the
    /// restart, with the same conversation and login.
    ///
    /// Once at a time (SessionsQuit): a second click while it runs does nothing.
    func restart(confirm: Bool = true, why: String = "Restart to update") {
        let quit = SessionsQuit.shared
        guard quit.beginRestart(why: why) else { return }
        let open = SessionsStore.shared.payload?.s.filter { $0.isOpen }.count ?? 0
        let keepsRunning = SBHandoff.available
        if confirm {
            let alert = NSAlert()
            alert.messageText = "Restart Switchboard to update to b\(installedBuild)?"
            alert.informativeText = open == 0
                ? "No sessions are open here."
                : keepsRunning
                ? "Every session's terminals, and the programs in them, keep running through the restart and come back in the same session and tab."
                : "\(open) session\(open == 1 ? "" : "s") open here will close and reopen with the same conversation and login after the restart. Their other tabs come back as new shells in the same folder; programs running in them stop. A session that is working right now stops its current step."
            alert.addButton(withTitle: "Restart now")
            alert.addButton(withTitle: "Later")
            guard alert.runModal() == .alertFirstButtonReturn else { quit.restartStopped(); return }
        }
        quit.restartConfirmed(handoff: keepsRunning, open: open, build: installedBuild)

        // Quit only once the list of sessions to reopen is saved (the fallback for any
        // terminal that cannot be handed over).
        quit.set("save", .running)
        let (ok, message) = Switchboard.shared.rememberOpen()
        guard ok else {
            // The quit window says what failed and that Switchboard stays open.
            quit.failed("save", why: message, next: "Switchboard stays open. Nothing changed.")
            return
        }
        quit.set("save", .done)
        // Hand the terminals to the holder: their programs keep running. If that cannot be
        // done, nothing has changed yet: say why and stay.
        if keepsRunning {
            let n = SessionsAPI.terminalList().count
            quit.set("handoff", .running, text: "Hand the terminals to the helper (\(n) \(n == 1 ? "terminal" : "terminals"))")
        } else {
            quit.set("handoff", .running)
        }
        switch SBHandoff.prepare() {
        case .failed(let why):
            quit.failed("handoff", why: why, next: "Switchboard did not restart. It stays open. Your terminals are as they were.")
            return
        case .unavailable:
            quit.set("handoff", .done, text: "Close the terminals",
                     detail: "This build has no helper. Programs in the terminals stop; the sessions reopen.")
        case .handedOver(let n):
            if n == 0 {
                quit.set("handoff", .skipped, detail: "No terminals are open.")
            } else {
                quit.set("handoff", .done, text: "Hand the terminals to the helper (\(n) \(n == 1 ? "terminal" : "terminals"))")
            }
        }
        // From now on the process ends within 5 s, whatever holds it: the new copy must find the
        // holder well inside the holder's wait (SBHandoff.holderWait).
        SessionsCEF.armQuitDeadline()
        let path = Bundle.main.bundleURL.path
        let pid = getpid()
        // A test copy keeps its own data folder and API file across the restart.
        let env = ProcessInfo.processInfo.environment
            .filter { $0.key.hasPrefix("SWITCHBOARD_") || $0.key == "SESSIONS_API_INFO" }
            .map { "--env \(Switchboard.shellQuote("\($0.key)=\($0.value)"))" }.joined(separator: " ")
        // Wait until this copy has fully quit, then open the new one. Never two at once.
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", "while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; sleep 0.3; /usr/bin/open \(env.isEmpty ? "" : "-g ")\(env) \(Switchboard.shellQuote(path))"]
        try? relaunch.run()
        // A timer in the common modes, not a main-queue block: terminate runs its own loop inside
        // this call, and a held main queue would stop the quit window and the API from updating.
        let go = Timer(timeInterval: 0.3, repeats: false) { _ in
            MainActor.assumeIsolated {
                UserDefaults.standard.set(true, forKey: "sessions.restoreAfterRestart")
                SessionsVersion.quittingForUpdate = true
                SessionsQuit.shared.terminateForRestart()
            }
        }
        RunLoop.main.add(go, forMode: .common)
    }
}

private let selectedBlueTitle = Color(red: 0.36, green: 0.52, blue: 1.0)

/// Shown at the right end of every window's title bar: name, build, and an
/// Update button when a newer build is installed.
struct SessionsTitlebarBadge: View {
    @ObservedObject var version = SessionsVersion.shared
    @ObservedObject var quit = SessionsQuit.shared

    var body: some View {
        HStack(spacing: 6) {
            Spacer(minLength: 0)
            // Back and forward between sessions (⌘[ ⌘]); hold, right-click or ▾ for the list.
            HStack(spacing: 2) {
                SessionsHistoryButtonView(back: true)
                SessionsHistoryButtonView(back: false)
            }
            .padding(.trailing, 4)
            Text(version.label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .help("Commit \(version.runningCommit)")
            if version.updateAvailable {
                // Off (grey, and it says why) while a quit or restart runs: one at a time.
                Button { version.restart() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: quit.busy ? "hourglass" : "arrow.down").font(.system(size: 9.5, weight: .bold))
                        Text(quit.busy ? (quit.restart ? "Restarting…" : "Quitting…") : "Restart to update to b\(version.installedBuild)")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(quit.busy ? Color.secondary : Color.white)
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(Capsule().fill(quit.busy ? Color.secondary.opacity(0.25) : selectedBlueTitle))
                }
                .buttonStyle(.plain)
                .disabled(quit.busy)
                .help(quit.busy ? "Switchboard is \(quit.restart ? "restarting" : "quitting") now."
                                : "Switchboard b\(version.installedBuild) is installed. You run b\(version.runningBuild).")
            }
        }
        .padding(.trailing, 10)
        .frame(width: 420, height: 28, alignment: .trailing)
    }
}

/// The title bar's ‹ or › (SessionsHistoryButton).
struct SessionsHistoryButtonView: NSViewRepresentable {
    let back: Bool
    func makeNSView(context: Context) -> SessionsHistoryButton { SessionsHistoryButton(back: back) }
    func updateNSView(_ view: SessionsHistoryButton, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SessionsHistoryButton, context: Context) -> CGSize? {
        CGSize(width: SessionsHistoryButton.width, height: SessionsHistoryButton.height)
    }
}

extension NSWindow {
    /// The title bar's ‹ and › buttons (for checks).
    @MainActor
    var sessionsHistoryButtons: [SessionsHistoryButton] {
        guard let vc = titlebarAccessoryViewControllers.first(where: { $0.identifier == NSUserInterfaceItemIdentifier("sessions.badge") }) else { return [] }
        var out: [SessionsHistoryButton] = []
        var stack: [NSView] = [vc.view]
        while let v = stack.popLast() {
            if let b = v as? SessionsHistoryButton { out.append(b) } else { stack += v.subviews }
        }
        return out.sorted { $0.isBack && !$1.isBack }
    }

    /// Add the name/version badge to the title bar once.
    @MainActor
    func addSessionsBadge() {
        let id = NSUserInterfaceItemIdentifier("sessions.badge")
        guard !titlebarAccessoryViewControllers.contains(where: { $0.identifier == id }) else { return }
        let host = NSHostingView(rootView: SessionsTitlebarBadge())
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 28)
        let vc = NSTitlebarAccessoryViewController()
        vc.identifier = id
        vc.view = host
        vc.layoutAttribute = .trailing
        addTitlebarAccessoryViewController(vc)
    }
}
