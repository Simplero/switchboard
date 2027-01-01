import AppKit
import Foundation
import MachO

/// Why the last run of Switchboard ended, in plain words (Calvin, 2026-12-31: "add logging so if it
/// does crash, we'll know why"). Everything is in crashes/ in Switchboard's data folder:
///
/// - breadcrumbs.log: what the app did (starts, restarts, page loads, briefs, API actions,
///   exceptions), one line each, written as it happens. At launch the last run's log becomes
///   breadcrumbs.prev.log.
/// - run-PID.json: this run goes on; a clean quit removes it. One left by a process that no longer
///   runs means the last run ended without quitting (a crash, a kill, a force quit, power loss).
/// - exception.txt: an Objective-C exception nobody caught, with its reason and stack, written
///   before the app dies.
/// - stderr.log: the app's standard error when it has none (Swift fatal errors with file and line,
///   Zig panics); stderr.prev.log is the last run's.
/// - YYYY-MM-DD-HHMMSS-bBUILD.txt: the report for a run that ended uncleanly: when, what stopped
///   it, the crashed thread's stack with function names and lines, the main thread, the exception,
///   standard error and the last 50 breadcrumbs.
/// - symbols/UUID/: each build's binaries (and dSYM, from the install script), so a crash of an
///   older build still gets names.
enum SBCrash {
    static let dir = SBPaths.data + "/crashes"
    static let symbolsDir = dir + "/symbols"
    static let crashFiles = SBPaths.home + "/.local/state/ghostty/crash"
    static let build = Bundle.main.object(forInfoDictionaryKey: "SessionsBuild") as? String ?? "?"
    static let commit = Bundle.main.object(forInfoDictionaryKey: "SessionsCommit") as? String ?? ""

    /// How the run before this one ended (set once, at start).
    struct LastRun {
        var pid: Int
        var build: String
        var startedAt: Double
        /// When its breadcrumbs last changed: about when it died.
        var endedAt: Double
        /// Runs before it that also ended uncleanly, in a row.
        var streak: Int
        /// It reopened sessions after an unclean end itself.
        var restored: Bool
    }
    nonisolated(unsafe) private(set) static var lastRun: LastRun?
    nonisolated(unsafe) private static var started = false
    nonisolated(unsafe) private static var startedAt: Double = 0
    nonisolated(unsafe) private static var streak = 0
    nonisolated(unsafe) private static var crumbFD: Int32 = -1
    nonisolated(unsafe) private static var crumbBytes = 0
    nonisolated(unsafe) private static var exceptionsLogged = 0
    private static let lock = NSLock()

    private static var markerPath: String { dir + "/run-\(getpid()).json" }

    // MARK: Start and quit

    /// First thing in main, before other threads run: how the last run ended, this run's marker,
    /// the breadcrumbs, the exception handlers, and standard error into a file.
    static func start() {
        guard !started else { return }
        started = true
        startedAt = Date().timeIntervalSince1970
        let fm = FileManager.default
        try? fm.createDirectory(atPath: symbolsDir, withIntermediateDirectories: true)
        // Markers of runs that are gone: the newest is the run before this one.
        let me = Int(getpid())
        var newest: (LastRun, Double)?
        for f in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where f.hasPrefix("run-") && f.hasSuffix(".json") {
            let p = dir + "/" + f
            guard let d = fm.contents(atPath: p), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let pid = (j["pid"] as? NSNumber)?.intValue else { try? fm.removeItem(atPath: p); continue }
            // Another Switchboard with this data folder still runs: its marker is its own.
            if pid != me, isSwitchboard(pid) { continue }
            let at = (j["at"] as? NSNumber)?.doubleValue ?? 0
            // The marker is touched every 30 s while the app runs (its last sign of life).
            let beat = ((try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? at
            let run = LastRun(pid: pid, build: j["build"] as? String ?? "?", startedAt: at, endedAt: max(at, beat),
                              streak: (j["streak"] as? NSNumber)?.intValue ?? 0, restored: j["restored"] as? Bool ?? false)
            if newest == nil || at > newest!.1 { newest = (run, at) }
            try? fm.removeItem(atPath: p)
        }
        // The last run's breadcrumbs and standard error: kept as .prev for its report.
        rotate("breadcrumbs.log")
        rotate("stderr.log")
        if var run = newest?.0 {
            let mod = (try? fm.attributesOfItem(atPath: dir + "/breadcrumbs.prev.log"))?[.modificationDate] as? Date
            run.endedAt = max(run.endedAt, mod?.timeIntervalSince1970 ?? run.startedAt)
            lastRun = run
            // Quick deaths in a row (under 3 minutes each); a run that lived longer starts over.
            streak = run.endedAt - run.startedAt < 180 ? run.streak + 1 : 1
        }
        writeMarker(restored: false)
        crumbFD = open(dir + "/breadcrumbs.log", O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
        redirectStandardError()
        installExceptionHandlers()
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        crumb("start pid \(me) b\(build) \(commit) \(os)" + (lastRun.map { " — the last run (pid \($0.pid), b\($0.build)) ended without quitting" } ?? ""))
    }

    /// The process runs this app's binary (a pid can be reused by any program after a crash).
    private static func isSwitchboard(_ pid: Int) -> Bool {
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(Int32(pid), &buf, UInt32(buf.count)) > 0 else { return false }
        return String(cString: buf).hasSuffix("/Contents/MacOS/" + ((Bundle.main.executablePath ?? "ghostty") as NSString).lastPathComponent)
    }

    private static func rotate(_ name: String) {
        let p = dir + "/" + name
        let prev = p.replacingOccurrences(of: ".log", with: ".prev.log")
        guard FileManager.default.fileExists(atPath: p) else { return }
        try? FileManager.default.removeItem(atPath: prev)
        try? FileManager.default.moveItem(atPath: p, toPath: prev)
    }

    private static func writeMarker(restored: Bool) {
        let j: [String: Any] = ["pid": Int(getpid()), "build": build, "at": startedAt, "streak": streak, "restored": restored]
        if let d = try? JSONSerialization.data(withJSONObject: j) { FileManager.default.createFile(atPath: markerPath, contents: d) }
    }

    /// This run reopens the sessions of a run that ended uncleanly: a crash while it does must not
    /// lead to the same again at every launch (SBCrash.shouldRestore).
    static func noteRestoring() { writeMarker(restored: true) }

    /// A clean quit: the next launch finds no marker.
    static func quitCleanly() {
        crumb("quit (clean)")
        try? FileManager.default.removeItem(atPath: markerPath)
    }

    /// Reopen the last run's sessions at this launch: it ended uncleanly, and it was not itself a
    /// run that reopened sessions and died within 3 minutes (a crash that the reopening causes would
    /// otherwise repeat at every launch; then the sidebar offers to reopen them instead).
    static var shouldRestore: Bool {
        guard let r = lastRun else { return false }
        // It ran a while (3 minutes or more): whatever ended it, its sessions come back.
        if r.endedAt - r.startedAt >= 180 { return true }
        // A quick death: not after a run that reopened sessions, nor after 3 quick deaths in a row.
        return !r.restored && r.streak < 3
    }

    // MARK: Breadcrumbs

    /// One line of what the app does, from any thread. A write() to an open file: a few µs.
    static func crumb(_ text: String) {
        guard crumbFD >= 0 else { return }
        var tv = timeval()
        gettimeofday(&tv, nil)
        var t = time_t(tv.tv_sec)
        var tm = tm()
        localtime_r(&t, &tm)
        let line = String(format: "%02d:%02d:%02d.%03d ", tm.tm_hour, tm.tm_min, tm.tm_sec, Int32(tv.tv_usec / 1000))
            + String(text.prefix(400)).replacingOccurrences(of: "\n", with: " ⏎ ") + "\n"
        lock.lock()
        defer { lock.unlock() }
        let n = line.utf8.count
        _ = line.withCString { write(crumbFD, $0, n) }
        crumbBytes += n
        // At 2 MB the file starts again with the older half kept in breadcrumbs.1.log.
        if crumbBytes > 2_000_000 {
            crumbBytes = 0
            let p = dir + "/breadcrumbs.log"
            rename(p, dir + "/breadcrumbs.1.log")
            close(crumbFD)
            crumbFD = open(p, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
        }
    }

    // MARK: Standard error

    /// When the app's standard error goes nowhere (started from the Dock or Finder), it goes into
    /// stderr.log: Swift's "Fatal error: … file X, line N" and Zig panics are written there just
    /// before the app stops. Kept under 4 MB (trimSoon).
    private static func redirectStandardError() {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(2, F_GETPATH, &path) == 0, String(cString: path) == "/dev/null" else { return }
        let fd = open(dir + "/stderr.log", O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return }
        dup2(fd, 2)
        close(fd)
        setvbuf(stderr, nil, _IONBF, 0)
    }

    /// Standard error over 4 MB starts again (the file is opened for appending, so writes go on).
    static func trimStandardError() {
        var st = stat()
        if fstat(2, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 4_000_000 { ftruncate(2, 0) }
    }

    // MARK: Exceptions

    private typealias Preprocessor = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    private typealias SetPreprocessor = @convention(c) (Preprocessor?) -> Preprocessor?
    nonisolated(unsafe) private static var previousPreprocessor: Preprocessor?
    nonisolated(unsafe) private static var previousHandler: (@convention(c) (NSException) -> Void)?

    /// Every Objective-C exception thrown is a breadcrumb (its name and reason: the minidump of the
    /// abort it may cause has neither). One nobody catches is also written to exception.txt with its
    /// stack, before AppKit's own handler ends the app.
    private static func installExceptionHandlers() {
        if let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_setExceptionPreprocessor") {
            let set = unsafeBitCast(p, to: SetPreprocessor.self)
            previousPreprocessor = set { obj in
                if let obj, SBCrash.exceptionsLogged < 100,
                   let e = Unmanaged<AnyObject>.fromOpaque(obj).takeUnretainedValue() as? NSException {
                    SBCrash.exceptionsLogged += 1
                    SBCrash.crumb("exception thrown: \(e.name.rawValue): \(e.reason ?? "")")
                }
                return SBCrash.previousPreprocessor?(obj) ?? obj
            }
        }
        installUncaughtHandler()
    }

    private static let uncaught: @convention(c) (NSException) -> Void = { e in
        let text = "Uncaught exception at \(Date())\n\(e.name.rawValue): \(e.reason ?? "")\n\n"
            + e.callStackSymbols.joined(separator: "\n") + "\n\nReturn addresses: "
            + e.callStackReturnAddresses.map { String(format: "0x%llx", $0.uint64Value) }.joined(separator: " ") + "\n"
        try? text.write(toFile: SBCrash.dir + "/exception.txt", atomically: false, encoding: .utf8)
        SBCrash.crumb("uncaught exception: \(e.name.rawValue): \(e.reason ?? "")")
        SBCrash.previousHandler?(e)
    }

    /// AppKit puts its own uncaught-exception handler in place when it starts (after main set
    /// ours): ours goes back in front of it at launch's end, and calls it after (QA copy: an
    /// exception in a main-queue block wrote no exception.txt).
    private static func installUncaughtHandler() {
        let current = NSGetUncaughtExceptionHandler()
        if let current, unsafeBitCast(current, to: UnsafeRawPointer.self) == unsafeBitCast(uncaught, to: UnsafeRawPointer.self) { return }
        previousHandler = current
        NSSetUncaughtExceptionHandler(uncaught)
    }

    // MARK: After launch

    /// In the background, a few seconds after launch: keep this build's binaries for later
    /// crashes, write reports for new crash files (and for an unclean end without one), and tell
    /// Switchboard's switch log where the report is.
    static func afterLaunch() {
        installUncaughtHandler()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8) {
            let t0 = Date()
            keepSymbols()
            let (written, lastReport) = writeReports()
            trimStandardError()
            crumb("crash check: \(written.count) report(s) in \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
            let others = written.count - (lastReport == nil ? 0 : 1)
            if lastReport != nil || others > 0 {
                DispatchQueue.main.async {
                    if let lastReport { SessionSwitchLog.line("The last run of Switchboard ended without quitting. Report: \(SBPaths.tilde(lastReport))") }
                    if others > 0 { SessionSwitchLog.line("\(others) report(s) of earlier crashes in \(SBPaths.tilde(dir))") }
                }
            }
        }
        // A sign of life: the marker's time, every 30 s (how long the run lived, when it ends uncleanly).
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            let path = markerPath
            DispatchQueue.global(qos: .utility).async { _ = utimes(path, nil) }
        }
        // Standard error stays under 4 MB.
        Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { _ in
            DispatchQueue.global(qos: .utility).async { trimStandardError() }
        }
    }

    /// The UUID of a loaded image (LC_UUID).
    private static func uuid(of header: UnsafePointer<mach_header>) -> String? {
        var p = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
        for _ in 0..<header.pointee.ncmds {
            let lc = p.assumingMemoryBound(to: load_command.self).pointee
            if lc.cmd == LC_UUID {
                let u = p.assumingMemoryBound(to: uuid_command.self).pointee.uuid
                return SBCrashReport.uuidString([u.0, u.1, u.2, u.3, u.4, u.5, u.6, u.7, u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15])
            }
            p = p.advanced(by: Int(lc.cmdsize))
        }
        return nil
    }

    /// The app's binary and libsbcef, once per build, in symbols/UUID/, unless the install script
    /// put the build's dSYM there (it has the names too, with file and line). The 6 newest builds
    /// stay (a dSYM is 90 MB, a binary 40 MB): a crash is reported at the next launch, which is
    /// nearly always the same build.
    private static func keepSymbols() {
        let fm = FileManager.default
        var images: [(path: String, uuid: String)] = []
        for i in 0..<_dyld_image_count() {
            guard let h = _dyld_get_image_header(i), let name = _dyld_get_image_name(i).map({ String(cString: $0) }) else { continue }
            let own = name == Bundle.main.executablePath || name.hasSuffix("/libsbcef.dylib")
            if own, let u = uuid(of: h) { images.append((name, u)) }
        }
        for (path, u) in images {
            let d = symbolsDir + "/" + u
            let name = (path as NSString).lastPathComponent
            let dst = d + "/" + name
            if fm.fileExists(atPath: dst) || fm.fileExists(atPath: d + "/" + name + ".dSYM") { continue }
            try? fm.createDirectory(atPath: d, withIntermediateDirectories: true)
            try? fm.copyItem(atPath: path, toPath: dst)
            try? "b\(build) \(commit)\n".write(toFile: d + "/build", atomically: true, encoding: .utf8)
        }
        let all = ((try? fm.contentsOfDirectory(atPath: symbolsDir)) ?? []).compactMap { u -> (String, Date)? in
            let m = (try? fm.attributesOfItem(atPath: symbolsDir + "/" + u))?[.modificationDate] as? Date
            return m.map { (u, $0) }
        }.sorted { $0.1 > $1.1 }
        for (u, _) in all.dropFirst(6) { try? fm.removeItem(atPath: symbolsDir + "/" + u) }
    }

    /// The symbols for a module of a crash: a dSYM first (file and line), then the binary kept for
    /// its build, then the running binary when it is the same build.
    private static func symbolFile(_ m: SBCrashReport.Module) -> String? {
        guard let u = m.uuid else { return nil }
        let fm = FileManager.default
        let d = symbolsDir + "/" + u
        for c in ["\(d)/\(m.name).dSYM/Contents/Resources/DWARF/\(m.name)", "\(d)/\(m.name)"] where fm.fileExists(atPath: c) { return c }
        return nil
    }

    private static func buildOf(_ m: SBCrashReport.Module?) -> String {
        guard let u = m?.uuid, let s = try? String(contentsOfFile: symbolsDir + "/" + u + "/build", encoding: .utf8) else { return "?" }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func tail(_ path: String, _ n: Int) -> [String] {
        guard let fh = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        try? fh.seek(toOffset: size > 64_000 ? size - 64_000 : 0)
        let text = String(decoding: fh.readDataToEndOfFile(), as: UTF8.self)
        return Array(text.split(separator: "\n", omittingEmptySubsequences: true).suffix(n).map(String.init))
    }

    private static func stamp(_ t: Double, _ f: String) -> String {
        let df = DateFormatter()
        df.dateFormat = f
        return df.string(from: Date(timeIntervalSince1970: t))
    }

    /// Reports for crash files not seen before (the last 60 days), and for an unclean end of the
    /// last run that left none. Returns the reports written.
    private static func writeReports() -> (all: [String], lastRun: String?) {
        let fm = FileManager.default
        let seenPath = dir + "/seen.txt"
        var seen = Set(((try? String(contentsOfFile: seenPath, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init))
        let tools = SBCrashReport.haveTools
        var written: [String] = []
        var lastReport: String?
        let files = ((try? fm.contentsOfDirectory(atPath: crashFiles)) ?? []).filter { $0.hasSuffix(".ghosttycrash") }.sorted()
        for f in files where !seen.contains(f) {
            seen.insert(f)
            let p = crashFiles + "/" + f
            let mod = ((try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            guard Date().timeIntervalSince1970 - mod < 60 * 86400, let data = fm.contents(atPath: p),
                  let (raw, eventAt) = SBCrashReport.minidump(inEnvelope: data), let dump = SBCrashReport.parse(raw) else { continue }
            let at = dump.at > 0 ? dump.at : (eventAt ?? mod)
            // The last run's crash: its breadcrumbs, standard error and exception go with it.
            let isLast = lastRun.map { dump.pid == $0.pid || (at >= $0.startedAt - 5 && at <= startedAt) } ?? false
            var names: [UInt64: String] = [:]
            let frames = dump.crashed + dump.main
            if tools {
                for m in Set(frames.compactMap { $0.module?.path }) {
                    guard let mod = dump.modules.first(where: { $0.path == m }), let sym = symbolFile(mod) else { continue }
                    names.merge(SBCrashReport.atos(binary: sym, loadAddress: mod.base, frames: frames.filter { $0.module?.path == m },
                                                   crashedPC: dump.crashed.first?.addr)) { a, _ in a }
                }
            }
            let app = dump.modules.first { $0.path.hasSuffix("/MacOS/ghostty") }
            let b = buildOf(app)
            var text = "Switchboard crash report\n\n"
            text += "When: \(stamp(at, "yyyy-MM-dd HH:mm:ss zzz"))"
            if dump.started > 0 { text += " (it ran \(Self.duration(at - dump.started)), from \(stamp(dump.started, "HH:mm:ss")))" }
            text += "\nBuild: \(b)   macOS build \(dump.os)   pid \(dump.pid)   \(dump.threadCount) threads\n"
            text += "What: \(SBCrashReport.what(dump))\n"
            text += "Crash file: \(SBPaths.tilde(p))\n"
            if names.isEmpty { text += "(No function names: " + (tools ? "this build's binary was not kept" : "no developer tools for atos") + ". Module offsets below.)\n" }
            text += "\nThe thread that crashed:\n" + SBCrashReport.stack(dump.crashed, names: names) + "\n"
            if !dump.main.isEmpty { text += "\nThe main thread at that moment:\n" + SBCrashReport.stack(Array(dump.main.prefix(30)), names: names) + "\n" }
            if isLast { text += lastRunDetails() }
            let out = dir + "/\(stamp(at, "yyyy-MM-dd-HHmmss"))-\(b.split(separator: " ").first ?? "b?").txt"
            try? text.write(toFile: out, atomically: true, encoding: .utf8)
            written.append(out)
            if isLast { lastReport = out }
        }
        // An unclean end with no crash file: killed, force quit, frozen and stopped, or power loss.
        if let r = lastRun, lastReport == nil {
            var text = "Switchboard ended without quitting\n\n"
            text += "Started: \(stamp(r.startedAt, "yyyy-MM-dd HH:mm:ss zzz")), build b\(r.build), pid \(r.pid)\n"
            text += "Last sign of life: \(stamp(r.endedAt, "yyyy-MM-dd HH:mm:ss")) (it ran about \(Self.duration(r.endedAt - r.startedAt)))\n"
            text += "What: no crash file. It was killed (Force Quit, kill, out of memory), stopped by a crash the crash handler could not record, or the Mac lost power or restarted.\n"
            text += lastRunDetails()
            let out = dir + "/\(stamp(r.endedAt, "yyyy-MM-dd-HHmmss"))-b\(r.build)-unclean.txt"
            try? text.write(toFile: out, atomically: true, encoding: .utf8)
            written.append(out)
            lastReport = out
        }
        try? seen.sorted().joined(separator: "\n").write(toFile: seenPath, atomically: true, encoding: .utf8)
        // The 40 newest reports stay.
        let reports = ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.first?.isNumber == true && $0.hasSuffix(".txt") }.sorted()
        for r in reports.dropLast(40) { try? fm.removeItem(atPath: dir + "/" + r) }
        return (written, lastReport)
    }

    /// The last run's exception, standard error and breadcrumbs, for its report.
    private static func lastRunDetails() -> String {
        var text = ""
        let fm = FileManager.default
        let ex = dir + "/exception.txt"
        if let r = lastRun, let m = (try? fm.attributesOfItem(atPath: ex))?[.modificationDate] as? Date,
           m.timeIntervalSince1970 >= r.startedAt, let e = try? String(contentsOfFile: ex, encoding: .utf8) {
            text += "\nUncaught Objective-C exception:\n" + e.prefix(8000) + "\n"
        }
        let err = tail(dir + "/stderr.prev.log", 30)
        if !err.isEmpty { text += "\nStandard error (last \(err.count) lines):\n" + err.joined(separator: "\n") + "\n" }
        var crumbs = tail(dir + "/breadcrumbs.prev.log", 50)
        if crumbs.count < 50 { crumbs = tail(dir + "/breadcrumbs.1.log", 50 - crumbs.count) + crumbs }
        if !crumbs.isEmpty { text += "\nWhat Switchboard did last (\(crumbs.count) breadcrumbs):\n" + crumbs.joined(separator: "\n") + "\n" }
        return text
    }

    static func duration(_ s: Double) -> String {
        let s = max(0, Int(s))
        if s < 120 { return "\(s) s" }
        if s < 7200 { return "\(s / 60) min" }
        return "\(s / 3600) h \(s % 3600 / 60) min"
    }

    /// A test build only (SWITCHBOARD_TEST_CRASH=trap|exception|fatal): crash on purpose, to check
    /// the report. Never in a copy that uses the real data folder.
    static func testCrashIfAsked() {
        guard SBPaths.overridden, let how = ProcessInfo.processInfo.environment["SWITCHBOARD_TEST_CRASH"],
              ["trap", "exception", "fatal"].contains(how) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
            crumb("test crash: \(how)")
            switch how {
            case "exception": NSException(name: .rangeException, reason: "SWITCHBOARD_TEST_CRASH", userInfo: nil).raise()
            case "fatal": fatalError("SWITCHBOARD_TEST_CRASH")
            default: DispatchQueue.global().async { let a: [Int] = []; _ = a[Int(getpid()) % 7 + 1] }   // "trap"
            }
        }
    }
}
