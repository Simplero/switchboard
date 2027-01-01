import AppKit
import Cocoa
import GhosttyKit

// Switchboard: the Chrome engine's framework loads now, while the app has one thread. Chromium's
// allocator takes over malloc while it loads, and a free() on another thread at that moment
// crashed the app (SessionsCEF.preload). ghostty_init below starts the first other threads.
let cefLoadSeconds = SessionsCEF.preload()
// Switchboard: how the last run ended, this run's breadcrumbs, exception handlers and standard
// error into a file, so a crash always leaves a report (SBCrash).
SBCrash.start()
if let s = cefLoadSeconds { SBCrash.crumb("Chrome engine framework loaded in \(Int(s * 1000)) ms") }

// Switchboard: programs in its terminals open links through $BROWSER (Claude Code does, for
// links you click in it), so a Doc opens next to its session and a dev page in Chrome. Set
// before ghostty_init: the core keeps the environment it starts with for every terminal.
SessionsLinkHelper.install()

// Initialize Ghostty global state. We do this once right away because the
// CLI APIs require it and it lets us ensure it is done immediately for the
// rest of the app.
if ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv) != GHOSTTY_SUCCESS {
    Ghostty.logger.critical("ghostty_init failed")

    // We also write to stderr if this is executed from the CLI or zig run
    switch Ghostty.launchSource {
    case .cli, .zig_run:
        let stderrHandle = FileHandle.standardError
        stderrHandle.write(
            "Ghostty failed to initialize! If you're executing Ghostty from the command line\n" +
            "then this is usually because an invalid action or multiple actions were specified.\n" +
            "Actions start with the `+` character.\n\n" +
            "View all available actions by running `ghostty +help`.\n")
        exit(1)

    case .app:
        // For the app we exit immediately. We should handle this case more
        // gracefully in the future.
        exit(1)
    }
}

// This will run the CLI action and exit if one was specified. A CLI
// action is a command starting with a `+`, such as `ghostty +boo`.
ghostty_cli_try_action()

_ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
