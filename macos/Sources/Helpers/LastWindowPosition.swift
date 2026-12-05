import Cocoa

/// Manages the persistence and restoration of window positions across app launches.
class LastWindowPosition {
    static let shared = LastWindowPosition()

    private let positionKey = "NSWindowLastPosition"

    @discardableResult
    func save(_ window: NSWindow?) -> Bool {
        // We should only save the frame if the window is visible.
        // This avoids overriding the previously saved one
        // with the wrong one when window decorations change while creating,
        // e.g. adding a toolbar affects the window's frame.
        guard let window, window.isVisible else { return false }
        let frame = window.frame
        let rect = [frame.origin.x, frame.origin.y, frame.size.width, frame.size.height]
        UserDefaults.ghostty.set(rect, forKey: positionKey)
        return true
    }

    /// Restores a previously saved window frame (or parts of it) onto the given window.
    ///
    /// - Parameters:
    ///   - window: The window whose frame should be updated.
    ///   - restoreOrigin: Whether to restore the saved position. Pass `false` when the
    ///     config specifies an explicit `window-position-x`/`window-position-y`.
    ///   - restoreSize: Whether to restore the saved size. Pass `false` when the config
    ///     specifies an explicit `window-width`/`window-height`.
    /// - Returns: `true` if the frame was modified, `false` if there was nothing to restore.
    @discardableResult
    func restore(_ window: NSWindow, origin restoreOrigin: Bool = true, size restoreSize: Bool = true) -> Bool {
        guard restoreOrigin || restoreSize else { return false }

        guard let values = UserDefaults.ghostty.array(forKey: positionKey) as? [Double],
              values.count >= 2 else { return false }

        let start = window.frame
        let startScreen = window.screen
        let saved = NSRect(x: values[0], y: values[1],
                           width: values.count >= 4 ? values[2] : start.width,
                           height: values.count >= 4 ? values[3] : start.height)

        // Switchboard: the screen the saved frame is on, not the screen the new window
        // happens to start on (the one you last used). Clamping the saved frame into the
        // start screen moved the whole window to that other display at each restart. Only
        // when no screen holds the saved frame (its display is gone) the start screen is used.
        let screens = NSScreen.screens
        let savedScreen = restoreOrigin
            ? Self.screenIndex(holding: saved, in: screens.map(\.frame)).map { screens[$0] }
            : nil
        guard let screen = savedScreen ?? startScreen ?? NSScreen.main else { return false }

        let newFrame = Self.placed(saved: saved, current: start, in: screen.visibleFrame,
                                   origin: restoreOrigin, size: restoreSize && values.count >= 4)
        window.setFrame(newFrame, display: true)

        // Switchboard: where the window went (at launch: the one window), so a report of a window on the
        // wrong display shows what happened.
        func r(_ x: NSRect) -> String { "\(Int(x.minX)),\(Int(x.minY)) \(Int(x.width))×\(Int(x.height))" }
        let from = startScreen.map { $0 == screen ? "" : "; it started on “\($0.localizedName)”" } ?? ""
        let why = savedScreen != nil ? "the screen of the saved frame"
            : restoreOrigin ? "no screen holds the saved frame" : "the position comes from the config"
        let text = "New window placed: \(r(newFrame)), saved \(r(saved)), on “\(screen.localizedName)” \(r(screen.frame)) (\(why))\(from)"
        MainActor.assumeIsolated { SessionSwitchLog.line(text) }
        return true
    }

    /// The index of the frame that shares the largest area with `rect`, or nil when none does.
    static func screenIndex(holding rect: NSRect, in frames: [NSRect]) -> Int? {
        var best: (index: Int, area: CGFloat)?
        for (i, f) in frames.enumerated() {
            let x = f.intersection(rect)
            guard !x.isNull else { continue }
            let area = x.width * x.height
            if area > 0, area > (best?.area ?? 0) { best = (i, area) }
        }
        return best?.index
    }

    /// The frame for the window: the saved origin and size (each only when asked), kept
    /// inside `visibleFrame`, the visible part of the screen it goes on.
    static func placed(saved: NSRect, current: NSRect, in visibleFrame: NSRect, origin restoreOrigin: Bool, size restoreSize: Bool) -> NSRect {
        var newFrame = current
        if restoreOrigin {
            newFrame.origin = saved.origin
        }

        if restoreSize {
            newFrame.size.width = min(saved.width, visibleFrame.width)
            newFrame.size.height = min(saved.height, visibleFrame.height)
        }

        // If the new frame is not constrained to the visible screen,
        // we need to shift it a little bit before AppKit does this for us,
        // so that we can save the correct size beforehand.
        // This fixes restoration while running UI tests,
        // where config is modified without switching apps,
        // which will not trigger `windowDidBecomeMain`.
        if restoreOrigin, !visibleFrame.contains(newFrame) {
            newFrame.origin.x = max(visibleFrame.minX, min(visibleFrame.maxX - newFrame.width, newFrame.origin.x))
            newFrame.origin.y = max(visibleFrame.minY, min(visibleFrame.maxY - newFrame.height, newFrame.origin.y))
        }
        return newFrame
    }
}
