import Foundation

/// The one-line status each session writes about itself with `switchboard status "…"`. The
/// sidebar card shows it on its summary line (Sort menu › Cards › Show the summary line).
/// Calvin, 2026-12-31: "each session can write his own one line status is the point".
@MainActor
final class SBStatus {
    static let shared = SBStatus()
    static var path: String { SBPaths.data + "/status.json" }
    /// Longer text is cut: it is one line on a card.
    static let maxLength = 120

    struct Line: Codable, Equatable {
        var t: String
        var at: Double
    }

    private(set) var lines: [String: Line] = [:]

    private init() {
        if let d = FileManager.default.contents(atPath: Self.path),
           let m = try? JSONDecoder().decode([String: Line].self, from: d) {
            lines = m
        }
    }

    /// The status of a session now (its key may have changed since it wrote it).
    func line(for key: String, was: String? = nil) -> Line? {
        lines[key] ?? was.flatMap { lines[$0] }
    }

    /// Sets (or, with empty text, takes away) the status of a session. Gives back the text kept.
    @discardableResult
    func set(_ key: String, _ text: String) -> String {
        let one = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        let kept = one.count > Self.maxLength ? String(one.prefix(Self.maxLength - 1)) + "…" : one
        if kept.isEmpty { lines[key] = nil } else { lines[key] = Line(t: kept, at: Date().timeIntervalSince1970) }
        save()
        return kept
    }

    private func save() {
        // Sessions that are gone for good: the registry no longer knows them. Keep at most 400.
        if lines.count > 400 {
            for (k, _) in lines.sorted(by: { $0.value.at < $1.value.at }).prefix(lines.count - 400) { lines[k] = nil }
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        if let d = try? enc.encode(lines) {
            let path = Self.path
            SBFiles.queue.async { _ = SBFiles.writeAtomic(d, path) }
        }
        DispatchQueue.main.async { Switchboard.shared.publish() }
    }

    // MARK: API (POST /sb/status {"k", "text"}, GET /sb/status?k=KEY)

    func api(method: String, query: [String: String], json j: [String: Any],
             respond: @MainActor (Int, Any) -> Void) {
        if method == "GET" {
            let k = SBReviewList.shared.currentKey(query["k"] ?? "")
            let l = lines[k]
            respond(200, ["ok": true, "text": l?.t ?? "", "at": l?.at ?? 0])
            return
        }
        guard let raw = j["k"] as? String, !raw.isEmpty else { respond(400, ["ok": false, "error": "Which session? (k)"]); return }
        let k = SBReviewList.shared.currentKey(raw)
        let kept = set(k, j["text"] as? String ?? "")
        respond(200, ["ok": true, "text": kept])
    }
}
