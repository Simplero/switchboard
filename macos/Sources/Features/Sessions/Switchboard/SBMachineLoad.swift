import Darwin
import Foundation

/// How busy each machine that runs your sessions is: this Mac and the machines of machines.json
/// (SBMachines). The sidebar shows it as the machine-load card next to the usage card.
///
/// Calvin, 2026-12-31: "let's add a card like this that shows load average on each machine I'm
/// running sessions on?" (om01 had just run at load 107 on 16 cores, its memory and swap full.)
///
/// - This Mac: read here every 30 s (getloadavg, the VM counters, the swap and the memory pressure).
///   No process starts for it.
/// - Another machine: no new connection. The look at the machines every 30 s
///   (Switchboard.lookAtMachines → SBMachines.running) already runs `switchboard-remote list`
///   over ssh; the same command prints the load and the memory after the list (`probe`).
/// - A machine that does not answer keeps its last reading, with when it was read: the card
///   says it does not answer.
enum SBMachineLoad {
    struct Reading {
        var cpus: Int
        /// The load averages over 1, 5 and 15 minutes.
        var load: [Double]
        /// Bytes. memAvail: what programs can still get (Linux MemAvailable; on a Mac free, inactive
        /// and speculative pages). Swap: total 0 = no swap (a Mac's swap grows as needed).
        var memTotal: Double
        var memAvail: Double
        var swapTotal: Double
        var swapUsed: Double
        /// A Mac's memory pressure (kern.memorystatus_vm_pressure_level): 1 normal, 2 warning, 4 critical.
        var pressure: Int?
        var at: Double
    }

    nonisolated(unsafe) private static var readings: [String: Reading] = [:]
    private static let lock = NSLock()

    static func reading(_ machine: String) -> Reading? {
        lock.lock()
        defer { lock.unlock() }
        return readings[machine]
    }

    static func set(_ machine: String, _ r: Reading) {
        lock.lock()
        readings[machine] = r
        lock.unlock()
    }

    /// The key of this Mac's reading.
    static let mac = "mac"

    // MARK: This Mac

    private static let host = mach_host_self()

    /// Read this Mac's load now (a few system calls, no process).
    static func readThisMac() {
        var avg = [Double](repeating: 0, count: 3)
        guard getloadavg(&avg, 3) == 3 else { return }
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        var avail = total
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
        }
        var page: vm_size_t = 0
        if kr == KERN_SUCCESS, host_page_size(host, &page) == KERN_SUCCESS {
            avail = Double(UInt64(stats.free_count) + UInt64(stats.inactive_count) + UInt64(stats.speculative_count)) * Double(page)
        }
        var sw = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        let hasSwap = sysctlbyname("vm.swapusage", &sw, &size, nil, 0) == 0
        var level: Int32 = 0
        var lsize = MemoryLayout<Int32>.size
        let hasLevel = sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &lsize, nil, 0) == 0
        set(mac, Reading(cpus: ProcessInfo.processInfo.activeProcessorCount, load: avg,
                         memTotal: total, memAvail: avail,
                         swapTotal: 0, swapUsed: hasSwap ? Double(sw.xsu_used) : 0,
                         pressure: hasLevel ? Int(level) : nil, at: Date().timeIntervalSince1970))
    }

    // MARK: Another machine

    /// Printed after `switchboard-remote list` (sh, Linux or a Mac): two lines the list never has.
    ///   sbload <cpus> <load 1> <load 5> <load 15>
    ///   sbmem <total kB> <available kB> <swap total kB> <swap used kB>
    static let probe = #"""
if [ -r /proc/loadavg ]; then
  echo "sbload $(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN) $(cut -d' ' -f1-3 /proc/loadavg)"
  awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} /^SwapTotal:/{s=$2} /^SwapFree:/{f=$2} END{printf "sbmem %.0f %.0f %.0f %.0f\n", t, a, s, s-f}' /proc/meminfo
elif command -v sysctl >/dev/null 2>&1; then
  echo "sbload $(sysctl -n hw.ncpu) $(sysctl -n vm.loadavg | tr -d '{}')"
  echo "sbmem $(( $(sysctl -n hw.memsize) / 1024 )) $(vm_stat | awk '/page size of/{ps=$8} /^Pages free:/{f=$3} /^Pages inactive:/{i=$3} /^Pages speculative:/{s=$3} END{gsub(/\./,"",f);gsub(/\./,"",i);gsub(/\./,"",s); printf "%.0f", (f+i+s)*ps/1024}') 0 0"
fi
"""#

    /// The reading in the output of `probe`, or nil when it has none.
    static func parse(_ out: String) -> Reading? {
        var cpus: Int?, load: [Double]?, mem: [Double]?
        for line in out.split(separator: "\n") {
            let w = line.split(separator: " ").map(String.init)
            if w.first == "sbload", w.count >= 5, let c = Int(w[1]) {
                let l = w[2...4].compactMap(Double.init).filter(\.isFinite)
                if l.count == 3 { cpus = c; load = l }
            } else if w.first == "sbmem", w.count >= 5 {
                let m = w[1...4].compactMap(Double.init).filter(\.isFinite)
                if m.count == 4 { mem = m.map { $0 * 1024 } }
            }
        }
        guard let cpus, cpus > 0, let load else { return nil }
        return Reading(cpus: cpus, load: load, memTotal: mem?[0] ?? 0, memAvail: mem?[1] ?? 0,
                       swapTotal: mem?[2] ?? 0, swapUsed: mem?[3] ?? 0, pressure: nil,
                       at: Date().timeIntervalSince1970)
    }

    // MARK: For the sidebar

    /// One entry per machine for the card: this Mac first, then each machine of machines.json
    /// that has open sessions, in that file's order. `open`: the open sessions by machine name
    /// ("" for this Mac). `answers`: whether the last look at a machine reached it.
    static func cards(open: [String: Int], machines: [SBMachines.Machine], answers: (String) -> (ok: Bool, why: String)?) -> [[String: Any]] {
        let gb = { (b: Double) in (b / 1_073_741_824 * 10).rounded() / 10 }
        func entry(_ key: String, name: String, sessions: Int) -> [String: Any] {
            var o: [String: Any] = ["n": name, "s": sessions]
            if let r = reading(key) {
                o["c"] = r.cpus
                o["l"] = r.load.map { ($0 * 100).rounded() / 100 }
                o["mt"] = gb(r.memTotal)
                o["ma"] = gb(r.memAvail)
                o["st"] = gb(r.swapTotal)
                o["su"] = gb(r.swapUsed)
                if let p = r.pressure { o["mp"] = p }
                o["at"] = Int(r.at)
            }
            return o
        }
        var out = [entry(mac, name: mac, sessions: open[""] ?? 0)]
        for m in machines where !m.isLocal {
            let n = open[m.name] ?? 0
            guard n > 0 else { continue }
            var o = entry(m.name, name: m.name, sessions: n)
            if let a = answers(m.name), !a.ok { o["off"] = true; o["why"] = a.why }
            out.append(o)
        }
        return out
    }
}
