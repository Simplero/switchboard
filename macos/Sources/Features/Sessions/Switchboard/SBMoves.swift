import Foundation

/// Work trees that `simplero-slot migrate` moved (an old ~/Simplero-N or ~/wt/NAME, now in
/// ~/Simplero/.slots): a closed session whose folder moved resumes in the new folder, with its
/// conversation (Calvin, 2026-12-15, picked "A": "Teach Switchboard to follow a moved tree").
///
/// simplero-slot writes each move on its machine to ~/.cache/simplero-slot/moves.json:
/// {"<new path>": ["<old path>", …]}. This Mac's file is read when a session resumes; the other
/// machines' files every 5 minutes (a missing or failed read keeps what was there). On the other
/// machines, and for sessions in tmux on this Mac, the helper (switchboard-remote attach) also
/// follows a move by itself and moves the conversation (SBMachines.helper, follow_move).
@MainActor
final class SBMoves {
    static let shared = SBMoves()
    static let every: Double = 300
    static let file = ".cache/simplero-slot/moves.json"

    private var remote: [String: [String: [String]]] = [:]
    private var timer: Timer?
    private var reading = false

    func start() {
        guard timer == nil else { return }
        Task { @MainActor in await self.readRemote() }
        timer = Timer.scheduledTimer(withTimeInterval: Self.every, repeats: true) { _ in
            Task { @MainActor in await SBMoves.shared.readRemote() }
        }
    }

    func readRemote() async {
        guard !reading else { return }
        reading = true
        defer { reading = false }
        for m in SBMachines.all where !m.isLocal {
            let r = await SBMachines.run(m, "cat \"$HOME/\(Self.file)\" 2>/dev/null", timeout: 20)
            guard r.status == 0, let d = Self.parse(Data(r.out.utf8)) else { continue }
            remote[m.name] = d
        }
    }

    static func parse(_ d: Data) -> [String: [String]]? {
        (try? JSONSerialization.jsonObject(with: d)) as? [String: [String]]
    }

    private static func local() -> [String: [String]] {
        FileManager.default.contents(atPath: SBPaths.home + "/" + file).flatMap(parse) ?? [:]
    }

    /// Where `folder` is now, when a recorded move took it (or the tree it is in) somewhere else.
    /// `machine`: nil for this Mac. The answer keeps the form of `folder` ("~/…" stays "~/…").
    func newFolder(of folder: String, machine: String?) -> String? {
        let moves = machine == nil ? Self.local() : (remote[machine!] ?? [:])
        return Self.map(folder, moves)
    }

    /// A path without its home folder ("~/x", "/Users/me/x" and "/home/me/x" are all "x"), so a
    /// folder kept as "~/…" matches the full paths in moves.json.
    static func underHome(_ p: String) -> (rest: String, tilde: Bool)? {
        if p == "~" { return ("", true) }
        if p.hasPrefix("~/") { return (String(p.dropFirst(2)), true) }
        let parts = p.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 3, parts[0].isEmpty, parts[1] == "Users" || parts[1] == "home" else { return nil }
        return (parts.dropFirst(3).joined(separator: "/"), false)
    }

    static func map(_ folder: String, _ moves: [String: [String]]) -> String? {
        guard let f = underHome(folder), !f.rest.isEmpty else { return nil }
        let prefix = f.tilde ? "~/" : String(folder.dropLast(f.rest.count))
        for (new, olds) in moves {
            guard let n = underHome(new), !n.rest.isEmpty else { continue }
            for old in olds {
                guard let o = underHome(old), !o.rest.isEmpty else { continue }
                if f.rest == o.rest { return prefix + n.rest }
                if f.rest.hasPrefix(o.rest + "/") { return prefix + n.rest + f.rest.dropFirst(o.rest.count) }
            }
        }
        return nil
    }
}
