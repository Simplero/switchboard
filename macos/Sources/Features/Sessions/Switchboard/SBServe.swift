import CryptoKit
import Foundation

/// The Switchboard node: the phone's way in on another machine, also when this Mac is closed,
/// asleep or offline.
///
/// Switchboard installs it on each machine of machines.json (switchboard-serve.py and
/// switchboard-rules.json from the app; a systemd user service on Linux, a launchd agent on a
/// Mac) and gives it this Mac's Phone Link sign-in (serve.json, 600). It speaks the phone's
/// protocol (SBRemote), reports itself to Simplero like a Mac (so the phone lists it by the
/// machine's name), and shows the sessions that run there in tmux (Claude, Codex, Grok,
/// Antigravity): state, conversation, summaries (Haiku on that machine's logins), terminal.
///
/// Every 30 s this Mac writes rows.json there: its rows for that machine's sessions (names, Board
/// column, pins, summaries), its logins and folders, and whether it sends phone alerts itself.
/// While rows.json is fresh, the node takes this Mac's summaries for the sessions shown here (no
/// second Haiku call) and leaves their alerts to this Mac. The phone shows each session once and
/// talks to the node for it. Sessions the phone started there while the Mac was away come into the
/// sidebar here.
@MainActor
enum SBServe {
    /// What was installed there in this run of Switchboard (by machine): the hash of the files.
    private static var installed: [String: String] = [:]
    private static var rowsSent: [String: (data: Data, at: Double)] = [:]

    static let env = ProcessInfo.processInfo.environment
    /// A test copy signs the server in with a test key instead of Simplero (SWITCHBOARD_SERVE_TESTKEY).
    static var testKey: String? { env["SWITCHBOARD_SERVE_TESTKEY"].flatMap { $0.isEmpty ? nil : $0 } }

    /// The service and its files, apart for a test machine entry (its own tmux server).
    static func suffix(_ m: SBMachines.Machine) -> String { m.tmux.map { "-" + $0 } ?? "" }
    static func unit(_ m: SBMachines.Machine) -> String { "switchboard-serve\(suffix(m))" }
    static func confPath(_ m: SBMachines.Machine) -> String { ".config/switchboard/serve\(suffix(m)).json" }
    static func stateDir(_ m: SBMachines.Machine, home: String) -> String { home + "/.cache/switchboard" + (m.tmux.map { "/" + $0 } ?? "") }
    /// The launchd agent's label on a Mac.
    static func label(_ m: SBMachines.Machine) -> String { "com.simplero.switchboard-serve\(suffix(m))" }
    static let rulesPath = ".local/share/switchboard/rules.json"

    static var script: Data? {
        Bundle.main.url(forResource: "switchboard-serve", withExtension: "py").flatMap { try? Data(contentsOf: $0) }
    }
    static var rules: Data? {
        Bundle.main.url(forResource: "switchboard-rules", withExtension: "json").flatMap { try? Data(contentsOf: $0) }
    }

    /// Whether each machine is a Mac (uname), asked once per run.
    private static var isMac: [String: Bool] = [:]

    /// Each look at the machines (every 30 s): install or update the server there, then the rows.
    static func sync(_ m: SBMachines.Machine, home: String) async {
        guard m.serve != false else { return }
        guard let key = SBAccount.shared.currentKey ?? testKey,
              let owner = SBRemote.readOwner() ?? SBAccount.shared.person else { return }
        await install(m, home: home, key: key, owner: owner)
        await sendRows(m, home: home)
    }

    private static func install(_ m: SBMachines.Machine, home: String, key: String, owner: SBRemote.Person) async {
        guard let script, let rules else { return }
        if isMac[m.name] == nil {
            let r = await SBMachines.run(m, "uname -s", timeout: 15)
            guard r.status == 0 else { return }
            isMac[m.name] = r.out.contains("Darwin")
        }
        let mac = isMac[m.name] == true
        var conf: [String: Any] = [
            "key": key, "server": SBAccount.server, "owner": ["id": owner.id, "name": owner.name, "server": owner.server],
            "name": m.name, "port": m.serve_port ?? 4480, "tmux": m.tmux ?? "switchboard", "state": stateDir(m, home: home),
            "build": SessionsVersion.shared.runningBuild, "rules": home + "/" + rulesPath,
            "logins": SBLogins.dirs.map { ["d": $0, "lg": SBLogins.short($0), "email": SBLogins.email($0)] },
        ]
        if let c = m.claude { conf["claude"] = c }
        if let p = m.projects { conf["projects"] = [p] }
        if let a = m.agents { conf["agents"] = a }
        if let h = m.agent_home { conf["agent_home"] = h }
        if let t = testKey {
            conf["test_key_sha256"] = SHA256.hash(data: Data(t.utf8)).map { String(format: "%02x", $0) }.joined()
            conf["report"] = false
        }
        guard let confData = try? JSONSerialization.data(withJSONObject: conf, options: [.sortedKeys, .prettyPrinted]) else { return }
        // The service finds claude, codex, grok, agy and tmux where they are installed there.
        let path = mac ? "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
            : "\(home)/.local/bin:\(home)/.local/share/mise/shims:/usr/local/bin:/usr/bin:/bin"
        let serviceFile: String
        let serviceText: String
        if mac {
            serviceFile = "Library/LaunchAgents/\(label(m)).plist"
            serviceText = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
              <key>Label</key><string>\(label(m))</string>
              <key>ProgramArguments</key>
              <array><string>/usr/bin/env</string><string>python3</string><string>\(home)/.local/bin/switchboard-serve</string><string>\(home)/\(confPath(m))</string></array>
              <key>EnvironmentVariables</key>
              <dict><key>PATH</key><string>\(path)</string><key>LANG</key><string>en_US.UTF-8</string></dict>
              <key>RunAtLoad</key><true/>
              <key>KeepAlive</key><true/>
              <key>ThrottleInterval</key><integer>10</integer>
              <!-- Only this server stops with the agent: a tmux server it started keeps running. -->
              <key>AbandonProcessGroup</key><true/>
              <key>StandardOutPath</key><string>\(stateDir(m, home: home))/node.log</string>
              <key>StandardErrorPath</key><string>\(stateDir(m, home: home))/node.log</string>
            </dict>
            </plist>

            """
        } else {
            serviceFile = ".config/systemd/user/\(unit(m)).service"
            serviceText = """
            [Unit]
            Description=Switchboard node: the iPhone app's way in to the sessions on this machine
            After=network-online.target

            [Service]
            ExecStart=/usr/bin/env python3 %h/.local/bin/switchboard-serve %h/\(confPath(m))
            Environment=PATH=\(path)
            Environment=LANG=C.UTF-8
            Restart=always
            RestartSec=10
            # Only this server stops with the service: a tmux server it started (a session the phone
            # started here) keeps running, with every agent in it.
            KillMode=process

            [Install]
            WantedBy=default.target

            """
        }
        let serviceData = Data(serviceText.utf8)
        let hash = SHA256.hash(data: script + rules + confData + serviceData).map { String(format: "%02x", $0) }.joined()
        if installed[m.name] == hash { return }
        let q = SBMachines.shq
        guard (await SBMachines.run(m, "mkdir -p .local/bin .local/share/switchboard \(q((confPath(m) as NSString).deletingLastPathComponent)) "
                                       + "\(q((serviceFile as NSString).deletingLastPathComponent)) \(q(stateDir(m, home: home)))", timeout: 15)).status == 0 else { return }
        for (data, path) in [(script, ".local/bin/switchboard-serve.new"), (rules, rulesPath + ".new"), (confData, confPath(m) + ".new"), (serviceData, serviceFile + ".new")] {
            guard await SBMachines.put(m, data, to: path) else { return }
        }
        // Only what changed is replaced; the service restarts only then (a phone's connection drops once).
        let swap = "set -e; changed=0; chmod 700 .local/bin/switchboard-serve.new; chmod 600 \(q(confPath(m) + ".new")); "
            + "for f in .local/bin/switchboard-serve \(q(rulesPath)) \(q(confPath(m))) \(q(serviceFile)); do "
            + "if cmp -s \"$f.new\" \"$f\"; then rm -f \"$f.new\"; else mv \"$f.new\" \"$f\"; changed=1; fi; done; "
        let start: String
        if mac {
            // launchd: the agent of the person signed in at that Mac (gui/<uid>), else their background domain.
            let plist = q(serviceFile)
            start = "d=gui/$(id -u); launchctl print $d >/dev/null 2>&1 || d=user/$(id -u); "
                + "if [ $changed = 1 ] || ! launchctl print $d/\(label(m)) >/dev/null 2>&1; then "
                + "launchctl bootout $d/\(label(m)) >/dev/null 2>&1 || true; launchctl bootstrap $d \(plist); fi; "
        } else {
            start = "systemctl --user daemon-reload; systemctl --user enable \(unit(m)) >/dev/null 2>&1; "
                + "if [ $changed = 1 ]; then systemctl --user restart \(unit(m)); else systemctl --user start \(unit(m)); fi; "
        }
        let r = await SBMachines.run(m, swap + start + "echo OK changed=$changed", timeout: 30)
        if r.out.contains("OK") {
            installed[m.name] = hash
            if r.out.contains("changed=1") { SessionSwitchLog.did("the Switchboard node on \(m.name) is installed or updated") }
        }
    }

    /// This Mac's rows for the sessions on `m`, with when (so the server there knows the Mac is up).
    private static func sendRows(_ m: SBMachines.Machine, home: String) async {
        let p = Switchboard.shared.payloadObject()
        let rows = ((p["s"] as? [[String: Any]]) ?? []).filter { $0["m"] as? String == m.name && $0["ar"] as? Bool != true }
        let body: [String: Any] = [
            "rows": rows, "folders": Switchboard.shared.usualFolders(),
            "logins": SBLogins.dirs.map { ["d": $0, "lg": SBLogins.short($0), "email": SBLogins.email($0)] },
            // This Mac sends the phone alerts of the sessions it shows (SBAlerts); the node sends the rest.
            "alerts": SBAccount.shared.currentKey != nil,
        ]
        guard let content = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return }
        let now = Date().timeIntervalSince1970
        var full = body
        full["at"] = Int(now)
        guard let data = try? JSONSerialization.data(withJSONObject: full, options: [.sortedKeys]) else { return }
        // Unchanged rows still go every minute: that is how the server knows this Mac is up.
        if let last = rowsSent[m.name], last.data == content, now - last.at < 55 { return }
        if await SBMachines.put(m, data, to: stateDir(m, home: home) + "/rows.json") { rowsSent[m.name] = (content, now) }
    }

    /// The sessions the phone started on `m` (the server's started.json) that run there now.
    static func startedThere(_ m: SBMachines.Machine, home: String) async -> [String: [String: Any]] {
        guard m.serve != false, let d = await SBMachines.fetch(m, stateDir(m, home: home) + "/started.json", timeout: 15),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: [String: Any]] else { return [:] }
        return j
    }
}
