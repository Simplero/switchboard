import Foundation

/// The top-level domains of dev servers. Their pages open in the session's browser and get page
/// recovery. .test is the Mac you sit at (puma-dev), .internal is om01's first one, and each machine
/// has its own (Calvin, 2026-11-29: "can we make up our own TLDs, like .om01, .m4, .m5, .st01 etc?").
///
/// machines.json gives a machine's TLD as "tld", and this Mac's own TLD and those of machines that
/// start no sessions from here as "tlds" at the top:
///
///     {"machines": [{"name": "om01", "tld": "om01"}], "tlds": ["m5", "m4"]}
enum SBDevHosts {
    static let fixed = ["test", "internal"]

    private struct File: Decodable {
        struct Machine: Decodable { let name: String; let tld: String? }
        let machines: [Machine]?
        let tlds: [String]?
    }

    private static let lock = NSLock()
    private static var cache: (mtime: Double, tlds: [String], machineOf: [String: String]) = (-1, fixed, [:])

    /// machines.json, read again when it changes. Callers come from any thread.
    private static func current() -> (tlds: [String], machineOf: [String: String]) {
        let path = SBMachines.path
        let m = ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        lock.lock(); defer { lock.unlock() }
        if m != cache.mtime {
            let file = FileManager.default.contents(atPath: path).flatMap { try? JSONDecoder().decode(File.self, from: $0) }
            var machineOf: [String: String] = [:]
            for machine in file?.machines ?? [] {
                if let t = clean(machine.tld) { machineOf[t] = machine.name }
            }
            let tlds = fixed + machineOf.keys.sorted() + (file?.tlds ?? []).compactMap(clean)
            var seen = Set<String>()
            cache = (m, tlds.filter { seen.insert($0).inserted }, machineOf)
        }
        return (cache.tlds, cache.machineOf)
    }

    private static func clean(_ tld: String?) -> String? {
        let t = (tld ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return t.range(of: #"^[a-z0-9-]+$"#, options: .regularExpression) == nil ? nil : t
    }

    /// Every dev TLD, without its dot: test, internal, om01, m5…
    static var tlds: [String] { current().tlds }

    /// A host on a dev TLD (any part before it).
    static func isDevHost(_ host: String) -> Bool {
        let h = host.lowercased()
        return tlds.contains { h.hasSuffix("." + $0) }
    }

    /// The machine whose TLD the host is on (om01 for us.simplero.om01). nil for .test and the rest.
    static func machine(ofHost host: String) -> String? {
        guard let tld = host.lowercased().split(separator: ".").last.map(String.init) else { return nil }
        return current().machineOf[tld]
    }
}
