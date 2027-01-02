import AppKit
import AVKit
import WebKit

/// A share kit's video, played over the whole Switchboard window (as a big screenshot shows,
/// SBReviewZoom): the player with its controls in the middle, the window dim around it. Esc, or a
/// click outside the video, closes it. ← → play the kit's other videos.
@MainActor
final class SBKitPlayer: NSView {
    private(set) static var current: SBKitPlayer?

    private let urls: [URL]
    private let labels: [String]
    private(set) var index: Int
    private let playerView = AVPlayerView()
    private let caption = NSTextField(labelWithString: "")
    private weak var before: NSResponder?
    private var size = CGSize(width: 16, height: 9)
    private var closeWatch: NSObjectProtocol?

    /// Play these videos (absolute paths), the one at `at` first, over the window of the page
    /// that asked (the main window when the list floats in its own panel).
    static func show(paths: [String], labels: [String], at: Int, from web: WKWebView) {
        current?.close()
        let urls = paths.map { URL(fileURLWithPath: $0) }
        guard !urls.isEmpty else { return }
        let w = (web.window is NSPanel ? nil : web.window) ?? SessionsAPI.mainWindow() ?? web.window
        guard let w, let host = w.contentView?.superview ?? w.contentView else { return }
        let p = SBKitPlayer(urls: urls, labels: labels, index: min(max(0, at), urls.count - 1))
        p.frame = host.bounds
        p.autoresizingMask = [.width, .height]
        host.addSubview(p, positioned: .above, relativeTo: nil)
        p.before = w.firstResponder
        w.makeFirstResponder(p)
        // The window goes: the video stops and the player goes with it.
        p.closeWatch = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak p] _ in
            MainActor.assumeIsolated { p?.close() }
        }
        current = p
    }

    private init(urls: [URL], labels: [String], index: Int) {
        self.urls = urls
        self.labels = labels
        self.index = index
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.84).cgColor
        playerView.controlsStyle = .floating
        playerView.wantsLayer = true
        playerView.layer?.cornerRadius = 6
        playerView.layer?.masksToBounds = true
        addSubview(playerView)
        caption.font = .systemFont(ofSize: 12, weight: .semibold)
        caption.textColor = NSColor.white.withAlphaComponent(0.85)
        caption.alignment = .center
        addSubview(caption)
        load()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func load() {
        playerView.player?.pause()
        let asset = AVURLAsset(url: urls[index])
        let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        playerView.player = player
        size = CGSize(width: 16, height: 9)
        // The video's shape, so the player fits it (a 9:16 video is tall, not letterboxed in 16:9).
        Task { @MainActor [weak self] in
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let v = try? await track.load(.naturalSize, .preferredTransform) else { return }
            let r = CGRect(origin: .zero, size: v.0).applying(v.1)
            guard let self, abs(r.width) > 0, abs(r.height) > 0 else { return }
            self.size = CGSize(width: abs(r.width), height: abs(r.height))
            self.needsLayout = true
        }
        player.play()
        let n = urls.count
        let label = index < labels.count ? labels[index] : ""
        caption.stringValue = (label.isEmpty ? "" : label + "  ·  ") + (n > 1 ? "\(index + 1) of \(n)  ·  ← → for the others  ·  " : "")
            + "Esc or a click outside the video closes it"
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let pad: CGFloat = 28
        caption.frame = NSRect(x: pad, y: 10, width: bounds.width - 2 * pad, height: 18)
        let box = NSRect(x: pad, y: 36, width: bounds.width - 2 * pad, height: bounds.height - 36 - pad)
        let s = min(box.width / size.width, box.height / size.height)
        let w = size.width * s, h = size.height * s
        playerView.frame = NSRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h).integral
    }

    /// For checks: what plays.
    var state: [String: Any] {
        ["index": index, "count": urls.count, "file": urls[index].lastPathComponent,
         "playing": (playerView.player?.rate ?? 0) > 0,
         "video": [playerView.frame.width, playerView.frame.height]]
    }

    func step(_ d: Int) {
        guard urls.count > 1 else { return }
        index = (index + d + urls.count) % urls.count
        load()
    }

    func close() {
        if let c = closeWatch { NotificationCenter.default.removeObserver(c); closeWatch = nil }
        playerView.player?.pause()
        playerView.player = nil
        let w = window
        removeFromSuperview()
        if Self.current === self { Self.current = nil }
        if let b = before, let w { w.makeFirstResponder(b) }
    }

    // Taken out of its window another way (the window's content changed): stop, as close does.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil, Self.current === self {
            if let c = closeWatch { NotificationCenter.default.removeObserver(c); closeWatch = nil }
            playerView.player?.pause()
            playerView.player = nil
            Self.current = nil
        }
    }

    override var acceptsFirstResponder: Bool { true }
    // Clicks on the video go to its controls; a click outside it closes.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard frame.contains(point) else { return nil }
        let p = convert(point, from: superview)
        if playerView.frame.contains(p) { return playerView.hitTest(p) ?? playerView }
        return self
    }
    override func mouseDown(with event: NSEvent) { close() }
    override func rightMouseDown(with event: NSEvent) { close() }
    override func scrollWheel(with event: NSEvent) {}

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: close()                 // Esc
        case 123: step(-1)               // ←
        case 124: step(1)                // →
        case 49:                         // space: play or pause
            if let p = playerView.player { p.rate > 0 ? p.pause() : p.play() }
        default: break
        }
    }

    override func cancelOperation(_ sender: Any?) { close() }
}
