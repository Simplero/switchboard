import Foundation

/// The rules Switchboard on the Mac and the Switchboard node on another machine
/// (switchboard-serve.py) both read, from one file: switchboard-rules.json in the app. How a
/// terminal says the agent works, asks for permission or is signed out (SBScreen), and the
/// summary prompt (SBBackground). Change them there, never in a copy.
///
/// SWITCHBOARD_RULES names another file (the parity check runs SBScreen outside the app).
enum SBRules {
    static let json: [String: Any] = {
        let override = ProcessInfo.processInfo.environment["SWITCHBOARD_RULES"] ?? ""
        let url = override.isEmpty ? Bundle.main.url(forResource: "switchboard-rules", withExtension: "json") : URL(fileURLWithPath: override)
        guard let url, let d = try? Data(contentsOf: url),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            fatalError("switchboard-rules.json is missing or broken")
        }
        return j
    }()

    /// A screen pattern by name; every pattern matches per line (^ and $ at line ends).
    static func screen(_ name: String) -> NSRegularExpression {
        guard let r = (json["screen"] as? [String: Any])?[name] as? [String: Any], let p = r["re"] as? String else {
            fatalError("switchboard-rules.json has no screen pattern “\(name)”")
        }
        var opts: NSRegularExpression.Options = .anchorsMatchLines
        if (r["flags"] as? String ?? "").contains("i") { opts.insert(.caseInsensitive) }
        // swiftlint:disable:next force_try
        return try! NSRegularExpression(pattern: p, options: opts)
    }

    /// What Haiku reads before the end of the terminal, for a session's summary.
    static let summaryPrompt: String = {
        guard let p = json["summary_prompt"] as? String, !p.isEmpty else { fatalError("switchboard-rules.json has no summary_prompt") }
        return p
    }()
}
