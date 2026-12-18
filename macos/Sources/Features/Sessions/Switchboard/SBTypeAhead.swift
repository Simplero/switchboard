import AppKit

/// What you type into a session while it starts (Calvin, 2026-12-17: "Whenever I speak or type into a
/// session that's closed, the moment I hit submit, that session should start, and then once it's ready
/// to receive input, then send the input to it.")
///
/// A closed session starts in a new terminal: a shell runs its resume command, then the agent loads.
/// Keys that come before the agent's prompt went to the shell or got lost. Now, from the moment the
/// terminal opens until the agent shows its prompt, Switchboard holds what you type, paste or dictate
/// there, shows it in a box on the terminal, and types it in once the prompt shows: with Return when
/// you pressed Return, else without (you go on typing). Esc drops it. A question the agent asks while
/// it starts (a permission) gets your keys as usual.
@MainActor
final class SBTypeAhead {
    static let shared = SBTypeAhead()

    private final class Held {
        let agent: String
        let ignore: String?
        let started: Double
        /// Messages you finished with Return, in order.
        var sent: [String] = []
        /// What you type now.
        var draft = ""
        /// The prompt first showed (it must stay a moment).
        var seenAt: Double?
        /// The agent asks something (a permission): your keys go to it.
        var asking = false
        var box: Box?
        init(agent: String, ignore: String?, started: Double) {
            self.agent = agent; self.ignore = ignore; self.started = started
        }
        var isEmpty: Bool { sent.isEmpty && draft.isEmpty }
    }

    private var held: [String: Held] = [:]
    private var timer: Timer?
    private static let timeout: Double = 90

    private var now: Double { Date().timeIntervalSince1970 }

    // MARK: Starting

    /// A terminal opened to start this agent: hold its keys until the agent's prompt shows.
    /// `ignore`: the command typed into its shell (a shell prompt can look like an agent's prompt).
    func begin(_ sf: String, agent: String, ignore: String?) {
        guard agent != "shell" else { return }
        held[sf] = Held(agent: agent, ignore: ignore, started: now)
        tick()
    }

    /// Whether this terminal's agent is starting (its keys wait).
    func isStarting(_ sf: String) -> Bool { held[sf] != nil }

    /// Whether this terminal's keys are held now.
    func holds(_ sf: String) -> Bool { held[sf].map { !$0.asking } ?? false }

    /// A message from a reply box (the conversation page, a quick reply): it goes in, with Return,
    /// once the agent shows its prompt.
    func queue(_ sf: String, _ text: String) {
        guard let h = held[sf] else { return }
        h.sent.append(text)
        show(sf, h)
    }

    // MARK: Keys (SurfaceView)

    /// A key in this terminal. True: held here (the terminal does not get it).
    func key(_ sf: String, _ event: NSEvent) -> Bool {
        guard let h = held[sf], !h.asking else { return false }
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if mods.contains(.command) {
            // ⌘V: the clipboard's text (Wispr Flow and other dictation paste this way).
            guard mods == [.command], event.charactersIgnoringModifiers?.lowercased() == "v" else { return false }
            return paste(sf)
        }
        if mods.contains(.control) {
            // ⌃U clears what you typed; ⌃C and the rest go to the terminal (stop it from starting).
            guard event.charactersIgnoringModifiers?.lowercased() == "u" else { return false }
            h.draft = ""
            show(sf, h)
            return true
        }
        switch event.keyCode {
        case 36, 76:   // Return, Enter
            if mods.contains(.shift) || mods.contains(.option) { h.draft += "\n" }
            else if !h.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { h.sent.append(h.draft); h.draft = "" }
        case 51:       // Delete
            if mods.contains(.option) {
                // ⌥⌫: the last word.
                var d = h.draft
                while d.last == " " { d.removeLast() }
                while let c = d.last, c != " ", c != "\n" { d.removeLast() }
                h.draft = d
            } else if !h.draft.isEmpty { h.draft.removeLast() }
        case 53:       // Esc: drop it all.
            h.sent = []; h.draft = ""
        default:
            text(sf, event.characters ?? "")
            return true
        }
        show(sf, h)
        return true
    }

    /// Text that came without a key you pressed (dictation), or a key's characters.
    /// True: held here.
    @discardableResult
    func text(_ sf: String, _ chars: String) -> Bool {
        guard let h = held[sf], !h.asking else { return false }
        // Only text: no arrows or function keys (U+F700…), no control characters.
        let clean = String(String.UnicodeScalarView(chars.unicodeScalars.filter {
            $0 == "\n" || ($0.value >= 0x20 && $0.value != 0x7f && !(0xF700...0xF8FF).contains($0.value))
        }))
        if !clean.isEmpty { h.draft += clean; show(sf, h) }
        return true
    }

    /// ⌘V or Edit › Paste in this terminal. True: held here.
    func paste(_ sf: String) -> Bool {
        guard let h = held[sf], !h.asking else { return false }
        // Not text (a picture, files): the terminal pastes it as usual.
        guard let s = NSPasteboard.general.string(forType: .string) else { return false }
        h.draft += s.replacingOccurrences(of: "\r\n", with: "\n")
        show(sf, h)
        return true
    }

    // MARK: Waiting for the prompt

    private func tick() {
        guard timer == nil, !held.isEmpty else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated { SBTypeAhead.shared.check() }
        }
    }

    private func check() {
        for (sf, h) in held {
            guard let view = SessionsAPI.surface(id: sf) else { end(sf); continue }   // the terminal closed
            let screen = SessionsAPI.activeText(of: view) ?? ""
            h.asking = SBScreen.state(screen) == "permission"
            // Claude: its prompt box with its footer (bypass permissions on, or "? for shortcuts" in the other modes).
            let ready = h.agent == "claude"
                ? SBSpares.atPrompt(view) || (SBScreen.agentPrompt(screen, ignore: h.ignore) && screen.contains("for shortcuts"))
                : SBScreen.agentPrompt(screen, ignore: h.ignore)
            if ready {
                // A moment after the prompt first shows, so the agent reads it as input.
                if let s = h.seenAt, now - s >= (h.agent == "claude" ? 0.3 : 1.0) { deliver(sf, h); continue }
                if h.seenAt == nil { h.seenAt = now }
            } else {
                h.seenAt = nil
            }
            if now - h.started > Self.timeout { timedOut(sf, h) }
        }
        if held.isEmpty { timer?.invalidate(); timer = nil }
    }

    /// The prompt shows: each finished message with Return (the agent queues the later ones), then
    /// what you were still typing, without Return.
    private func deliver(_ sf: String, _ h: Held) {
        end(sf)
        let msgs = h.sent, draft = h.draft
        guard !msgs.isEmpty || !draft.isEmpty else { return }
        var delay = 0.0
        for m in msgs {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { _ = SessionsAPI.sendInput(sf, text: m, enter: true) }
            delay += 0.8
        }
        if !draft.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { _ = SessionsAPI.sendInput(sf, text: draft, enter: false) }
        }
    }

    /// No prompt in 90 seconds: the keys are the terminal's again. What you typed did not go: it is
    /// on the clipboard, and the box says so.
    private func timedOut(_ sf: String, _ h: Held) {
        let all = (h.sent + (h.draft.isEmpty ? [] : [h.draft])).joined(separator: "\n\n")
        let box = h.box
        held[sf] = nil
        guard !all.isEmpty, let box else { box?.finish(); return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(all, forType: .string)
        box.failed("The agent did not get to its prompt in 90 seconds, so this did not go in. It is on the clipboard.")
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { box.finish() }
    }

    private func end(_ sf: String) {
        held[sf]?.box?.finish()
        held[sf] = nil
    }

    // MARK: The box

    private func show(_ sf: String, _ h: Held) {
        if h.isEmpty { h.box?.finish(); h.box = nil; return }
        if h.box == nil { h.box = Box.show(on: SessionsAPI.surface(id: sf), agent: h.agent) }
        h.box?.set(sent: h.sent, draft: h.draft)
    }

    /// On the terminal's bottom right, as the file-copy box: what goes in once the agent is ready.
    final class Box: NSVisualEffectView {
        private let title = NSTextField(labelWithString: "")
        private let body = NSTextField(wrappingLabelWithString: "")
        private let foot = NSTextField(labelWithString: "")
        private let spinner = NSProgressIndicator()

        static func show(on view: NSView?, agent: String) -> Box? {
            guard let view else { return nil }
            let b = Box(agent: agent)
            view.addSubview(b)
            NSLayoutConstraint.activate([
                b.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
                b.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -14),
                b.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 14),
            ])
            return b
        }

        private init(agent: String) {
            super.init(frame: .zero)
            material = .hudWindow
            blendingMode = .withinWindow
            state = .active
            wantsLayer = true
            layer?.cornerRadius = 8
            translatesAutoresizingMaskIntoConstraints = false
            let name = ["claude": "Claude", "codex": "Codex", "grok": "Grok", "agy": "Antigravity"][agent] ?? "The agent"
            title.font = .systemFont(ofSize: 12, weight: .semibold)
            title.stringValue = "\(name) is starting"
            body.font = .systemFont(ofSize: 12)
            body.maximumNumberOfLines = 4
            body.lineBreakMode = .byTruncatingHead
            foot.font = .systemFont(ofSize: 11)
            foot.textColor = .secondaryLabelColor
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.isIndeterminate = true
            for v in [title, body, foot, spinner] as [NSView] {
                v.translatesAutoresizingMaskIntoConstraints = false
                addSubview(v)
            }
            let w = widthAnchor.constraint(equalToConstant: 380)
            w.priority = .defaultHigh
            NSLayoutConstraint.activate([
                spinner.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
                spinner.centerYAnchor.constraint(equalTo: title.centerYAnchor),
                spinner.widthAnchor.constraint(equalToConstant: 14),
                spinner.heightAnchor.constraint(equalToConstant: 14),
                title.leadingAnchor.constraint(equalTo: spinner.trailingAnchor, constant: 7),
                title.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
                title.topAnchor.constraint(equalTo: topAnchor, constant: 9),
                body.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
                body.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                body.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 6),
                foot.leadingAnchor.constraint(equalTo: body.leadingAnchor),
                foot.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
                foot.topAnchor.constraint(equalTo: body.bottomAnchor, constant: 6),
                foot.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
                w,
            ])
            spinner.startAnimation(nil)
            setAccessibilityElement(true)
            setAccessibilityRole(.group)
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        func set(sent: [String], draft: String) {
            let all = sent + (draft.isEmpty ? [] : [draft + "▏"])
            body.stringValue = all.joined(separator: "\n")
            foot.stringValue = draft.isEmpty
                ? (sent.count == 1 ? "Sends once it is ready." : "They send once it is ready.") + "  Esc drops it."
                : "Return sends it once it is ready.  Esc drops it."
            setAccessibilityLabel(title.stringValue + ". " + body.stringValue + ". " + foot.stringValue)
        }

        func failed(_ why: String) {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            title.stringValue = "Not sent"
            foot.stringValue = why
            foot.lineBreakMode = .byWordWrapping
            foot.maximumNumberOfLines = 3
        }

        func finish() {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.2
                animator().alphaValue = 0
            }, completionHandler: { MainActor.assumeIsolated { self.removeFromSuperview() } })
        }
    }
}
