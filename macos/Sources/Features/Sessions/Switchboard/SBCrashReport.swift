import Foundation

/// Turns the crash file Ghostty's crash handler leaves (~/.local/state/ghostty/crash/*.ghosttycrash,
/// a Sentry envelope with a minidump in it) into a short text: when, what stopped the app, and the
/// crashed thread's stack with function names. It reads only the minidump's structure (threads,
/// modules, the crashed thread's registers, stack words); it never copies memory contents into the
/// report, because the dump holds the app's environment and maybe secrets.
///
/// Foundation only, so it can be checked on its own against real crash files.
enum SBCrashReport {
    struct Module {
        var base: UInt64
        var size: UInt64
        var path: String
        var uuid: String?
        var name: String { (path as NSString).lastPathComponent }
    }

    struct Frame {
        var addr: UInt64
        var module: Module?
        /// The module offset, for modules (and tools) that have no names.
        var offset: UInt64 { module.map { addr &- $0.base } ?? addr }
    }

    struct Dump {
        /// When it crashed (the dump's time stamp) and when the process started (0: unknown).
        var at: Double = 0
        var started: Double = 0
        var pid: Int = 0
        var os = ""
        var exceptionType: UInt32 = 0
        var exceptionCode: UInt32 = 0
        var exceptionAddress: UInt64 = 0
        var crashedThread: UInt32 = 0
        var crashed: [Frame] = []
        /// The first thread of the list (the main thread), when it is not the one that crashed.
        var main: [Frame] = []
        var threadCount = 0
        var modules: [Module] = []
    }

    // MARK: Envelope

    /// The minidump and the event's time from a Sentry envelope: a header line, then items, each a
    /// JSON header line with its `length` and that many bytes.
    static func minidump(inEnvelope d: Data) -> (dump: Data, eventAt: Double?)? {
        var pos = d.startIndex
        guard let first = d[pos...].firstIndex(of: 0x0A) else { return nil }
        pos = d.index(after: first)
        var dump: Data?
        var eventAt: Double?
        while pos < d.endIndex {
            guard let nl = d[pos...].firstIndex(of: 0x0A),
                  let h = try? JSONSerialization.jsonObject(with: d[pos..<nl]) as? [String: Any] else { break }
            pos = d.index(after: nl)
            let len = (h["length"] as? NSNumber)?.intValue ?? 0
            guard len >= 0, len <= d.endIndex - pos else { break }
            let body = d[pos..<(pos + len)]
            pos += len
            if pos < d.endIndex, d[pos] == 0x0A { pos = d.index(after: pos) }
            if h["type"] as? String == "event",
               let ev = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                if let n = ev["timestamp"] as? NSNumber { eventAt = n.doubleValue }
                else if let s = ev["timestamp"] as? String {
                    let f = ISO8601DateFormatter()
                    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                    eventAt = (f.date(from: s) ?? ISO8601DateFormatter().date(from: s))?.timeIntervalSince1970
                }
            }
            if h["attachment_type"] as? String == "event.minidump" || (h["filename"] as? String ?? "").hasSuffix(".dmp") {
                dump = Data(body)
            }
        }
        return dump.map { ($0, eventAt) }
    }

    // MARK: Minidump

    private struct Reader {
        let d: Data
        func u16(_ o: Int) -> UInt16? { o >= 0 && o + 2 <= d.count ? d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt16.self) } : nil }
        func u32(_ o: Int) -> UInt32? { o >= 0 && o + 4 <= d.count ? d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt32.self) } : nil }
        func u64(_ o: Int) -> UInt64? { o >= 0 && o + 8 <= d.count ? d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt64.self) } : nil }
        /// A minidump string (length in bytes, then UTF-16LE).
        func string(_ rva: Int) -> String? {
            guard let n = u32(rva).map(Int.init), n <= 4096, rva + 4 + n <= d.count else { return nil }
            return String(data: d.subdata(in: (rva + 4)..<(rva + 4 + n)), encoding: .utf16LittleEndian)
        }
    }

    /// Where a list's entries start: after its count, with the 4 bytes of padding some writers put there.
    private static func listStart(_ r: Reader, rva: Int, size: Int, entry: Int) -> (count: Int, first: Int)? {
        guard let n = r.u32(rva).map(Int.init), n < 100_000 else { return nil }
        let pad = size - 4 - n * entry
        return (n, rva + 4 + (pad == 4 ? 4 : 0))
    }

    static func parse(_ data: Data) -> Dump? {
        let r = Reader(d: data)
        guard r.u32(0) == 0x504d_444d, let count = r.u32(8), let dir = r.u32(12).map(Int.init), count < 1000 else { return nil }
        var out = Dump()
        out.at = Double(r.u32(20) ?? 0)
        var streams: [UInt32: (size: Int, rva: Int)] = [:]
        for i in 0..<Int(count) {
            let o = dir + 12 * i
            guard let t = r.u32(o), let s = r.u32(o + 4), let a = r.u32(o + 8) else { return nil }
            if streams[t] == nil { streams[t] = (Int(s), Int(a)) }
        }
        // Modules (4): base, size, name, and the UUID from the CodeView record.
        if let m = streams[4], let l = listStart(r, rva: m.rva, size: m.size, entry: 108) {
            for i in 0..<l.count {
                let o = l.first + 108 * i
                guard let base = r.u64(o), let size = r.u32(o + 8), let nameRVA = r.u32(o + 20) else { break }
                var mod = Module(base: base, size: UInt64(size), path: r.string(Int(nameRVA)) ?? "?")
                if let cvSize = r.u32(o + 76), let cvRVA = r.u32(o + 80).map(Int.init), cvSize >= 20,
                   r.u32(cvRVA) == 0x5344_5352, cvRVA + 20 <= data.count {
                    // RSDS: the Mach-O UUID as a GUID, whose first three fields are little-endian.
                    let b = [UInt8](data.subdata(in: (cvRVA + 4)..<(cvRVA + 20)))
                    mod.uuid = uuidString([b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6]] + b[8...])
                }
                out.modules.append(mod)
            }
        }
        // System info (7): the OS build ("26B131").
        if let s = streams[7], let rva = r.u32(s.rva + 24).map(Int.init) { out.os = r.string(rva) ?? "" }
        // Misc info (15): the pid and when the process started.
        if let s = streams[15], s.size >= 16 {
            let flags = r.u32(s.rva + 4) ?? 0
            if flags & 1 != 0 { out.pid = Int(r.u32(s.rva + 8) ?? 0) }
            if flags & 2 != 0 { out.started = Double(r.u32(s.rva + 12) ?? 0) }
        }
        // Memory: the memory list (5) and each thread's stack, to follow frame pointers.
        var regions: [(start: UInt64, size: Int, rva: Int)] = []
        if let m = streams[5], let l = listStart(r, rva: m.rva, size: m.size, entry: 16) {
            for i in 0..<l.count {
                let o = l.first + 16 * i
                guard let st = r.u64(o), let sz = r.u32(o + 8), let rv = r.u32(o + 12) else { break }
                regions.append((st, Int(sz), Int(rv)))
            }
        }
        var threads: [(id: UInt32, ctx: Int)] = []
        if let t = streams[3], let l = listStart(r, rva: t.rva, size: t.size, entry: 48) {
            out.threadCount = l.count
            for i in 0..<l.count {
                let o = l.first + 48 * i
                guard let id = r.u32(o), let st = r.u64(o + 24), let sz = r.u32(o + 32), let rv = r.u32(o + 36),
                      let ctx = r.u32(o + 44) else { break }
                regions.append((st, Int(sz), Int(rv)))
                threads.append((id, Int(ctx)))
            }
        }
        func word(_ a: UInt64) -> UInt64? {
            for g in regions where a >= g.start && a + 8 <= g.start + UInt64(g.size) {
                return r.u64(g.rva + Int(a - g.start))
            }
            return nil
        }
        let modules = out.modules
        func module(_ a: UInt64) -> Module? { modules.first { a >= $0.base && a < $0.base + $0.size } }
        // ARM64 context: flags and cpsr (8 bytes), x0…x28, fp, lr, sp, then pc.
        func walk(_ ctx: Int) -> [Frame] {
            guard let pc = r.u64(ctx + 8 + 32 * 8), let lr = r.u64(ctx + 8 + 30 * 8), var fp = r.u64(ctx + 8 + 29 * 8) else { return [] }
            let mask: UInt64 = 0x0000_7fff_ffff_ffff
            var addrs = [pc & mask]
            var chain: [UInt64] = []
            var seen = Set<UInt64>()
            while fp != 0, !seen.contains(fp), chain.count < 80, let ret = word(fp + 8) {
                seen.insert(fp)
                if ret & mask != 0 { chain.append(ret & mask) }
                guard let next = word(fp), next > fp else { break }
                fp = next
            }
            // The link register is the caller when the crashed function had not saved it yet.
            if chain.first != lr & mask, module(lr & mask) != nil { addrs.append(lr & mask) }
            addrs += chain
            return addrs.map { Frame(addr: $0, module: module($0)) }
        }
        // Exception (6): the thread, the Mach exception, its code and address, and the context.
        if let e = streams[6] {
            out.crashedThread = r.u32(e.rva) ?? 0
            out.exceptionType = r.u32(e.rva + 8) ?? 0
            out.exceptionCode = r.u32(e.rva + 12) ?? 0
            out.exceptionAddress = r.u64(e.rva + 24) ?? 0
            if let ctx = r.u32(e.rva + 164).map(Int.init) { out.crashed = walk(ctx) }
        }
        if let first = threads.first, first.id != out.crashedThread { out.main = walk(first.ctx) }
        if out.crashed.isEmpty, let t = threads.first(where: { $0.id == out.crashedThread }) { out.crashed = walk(t.ctx) }
        return out
    }

    static func uuidString(_ b: [UInt8]) -> String {
        guard b.count == 16 else { return "" }
        let h = b.map { String(format: "%02X", $0) }.joined()
        let i = h.startIndex
        func s(_ a: Int, _ n: Int) -> Substring { h[h.index(i, offsetBy: a)..<h.index(i, offsetBy: a + n)] }
        return "\(s(0, 8))-\(s(8, 4))-\(s(12, 4))-\(s(16, 4))-\(s(20, 12))"
    }

    // MARK: Words

    /// The Mach exception in plain words.
    static func what(_ d: Dump) -> String {
        let addr = String(format: "0x%llx", d.exceptionAddress)
        switch d.exceptionType {
        case 1: return "EXC_BAD_ACCESS: it read or wrote memory it may not (address \(addr)); a freed object or a bad pointer"
        case 2: return "EXC_BAD_INSTRUCTION"
        case 3: return "EXC_ARITHMETIC (a division by zero or similar)"
        case 5:
            // Breakpad's codes: 0x10002 abort(), 0x10003 another signal.
            if d.exceptionCode == 0x10002 { return "SIGABRT: abort() (an uncaught exception, a failed check, or a malloc error)" }
            return "EXC_SOFTWARE (a signal), code 0x\(String(d.exceptionCode, radix: 16))"
        case 6: return "EXC_BREAKPOINT: a trap (a Swift runtime check such as a force unwrap, index out of range or overflow, or a deliberate crash in Chromium)"
        case 10: return "EXC_CRASH"
        case 11: return "EXC_RESOURCE (too much memory, CPU or wakeups)"
        case 12: return "EXC_GUARD (a guarded file descriptor or port was misused)"
        default: return "Mach exception \(d.exceptionType), code \(d.exceptionCode), address \(addr)"
        }
    }

    /// Names for frames: `names` maps an address to "function (file:line)" for the modules that
    /// have symbols; the rest show as module + offset.
    static func stack(_ frames: [Frame], names: [UInt64: String]) -> String {
        frames.enumerated().map { i, f in
            let where_ = names[f.addr] ?? (f.module.map { "\($0.name) + 0x\(String(f.offset, radix: 16))" } ?? String(format: "0x%llx", f.addr))
            return String(format: "%3d  ", i) + where_
        }.joined(separator: "\n")
    }

    /// Function names from a binary (or its dSYM) with atos. Return addresses point after the call,
    /// so each is looked up one byte earlier, except the frame that crashed.
    static func atos(binary: String, loadAddress: UInt64, frames: [Frame], crashedPC: UInt64?) -> [UInt64: String] {
        let addrs = Array(Set(frames.map(\.addr))).sorted()
        guard !addrs.isEmpty, FileManager.default.fileExists(atPath: binary) else { return [:] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/atos")
        p.arguments = ["-o", binary, "-arch", "arm64", "-l", String(format: "0x%llx", loadAddress)]
            + addrs.map { String(format: "0x%llx", $0 == crashedPC ? $0 : $0 - 1) }
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [:] }
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var names: [UInt64: String] = [:]
        for (a, l) in zip(addrs, lines) where !l.isEmpty && !l.hasPrefix("0x") {
            // "func (in ghostty) (File.swift:12)" → "func (File.swift:12)"
            names[a] = l.replacingOccurrences(of: #" \(in [^)]+\)"#, with: "", options: .regularExpression)
        }
        return names
    }

    /// Developer tools (atos) are installed: asking for atos without them opens a dialog.
    static var haveTools: Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        p.arguments = ["-p"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0 && FileManager.default.isExecutableFile(atPath: "/usr/bin/atos")
    }
}
