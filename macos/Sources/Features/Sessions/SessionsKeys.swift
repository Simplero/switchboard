import AppKit
import Carbon
import ObjectiveC

// The Edit menu's keys, and keys for checks.
//
// The Edit menu: Ghostty gives a menu item the key of its config binding, and its bindings for
// copy, paste, undo and redo are "performable" ones, which give the menu no key. So Copy, Paste,
// Undo and Redo had no ⌘C ⌘V ⌘Z ⇧⌘Z, and there was no Cut and no Paste and Match Style: the
// address field, the find field and the note got none of these keys (Calvin, 2026-12-01: "Command
// C, copy to clipboard, does not work in the built-in browser"). standardEditKeys gives them the
// standard Mac keys. A terminal is not changed: it takes its bindings before the menu sees a key.
//
// Keys for checks: a key event as the keyboard makes it, from its key code and modifiers, with the
// characters the current keyboard layout gives (Dvorak too). The /sb/keypress route sends such
// events through the app's own event loop (the key monitors, the window's views, the menu, then
// the view with the keyboard), as a key press goes.
@MainActor
enum SessionsKeys {
    /// The Edit menu gets the standard Mac keys where the config gives none, and Cut and Paste and
    /// Match Style (after each sync of the menu's keys with the config).
    static func standardEditKeys() {
        guard let menu = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: { $0.items.contains { $0.action == #selector(NSText.copy(_:)) } })
        else { return }
        func item(_ action: Selector) -> NSMenuItem? { menu.items.first { $0.action == action } }
        func add(_ title: String, _ action: Selector, after: Selector) {
            guard item(action) == nil, let a = item(after) else { return }
            menu.insertItem(NSMenuItem(title: title, action: action, keyEquivalent: ""), at: menu.index(of: a) + 1)
        }
        if item(#selector(NSText.cut(_:))) == nil, let copy = item(#selector(NSText.copy(_:))) {
            menu.insertItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: ""), at: menu.index(of: copy))
        }
        add("Paste and Match Style", #selector(NSTextView.pasteAsPlainText(_:)), after: #selector(NSText.paste(_:)))
        let keys: [(Selector, String, NSEvent.ModifierFlags)] = [
            (Selector(("undo:")), "z", .command), (Selector(("redo:")), "z", [.command, .shift]),
            (#selector(NSText.cut(_:)), "x", .command), (#selector(NSText.copy(_:)), "c", .command),
            (#selector(NSText.paste(_:)), "v", .command), (#selector(NSTextView.pasteAsPlainText(_:)), "v", [.command, .option, .shift]),
            (#selector(NSText.selectAll(_:)), "a", .command),
        ]
        for (action, key, mods) in keys {
            guard let it = item(action), it.keyEquivalent.isEmpty else { continue }
            it.keyEquivalent = key
            it.keyEquivalentModifierMask = mods
        }
    }

    /// An Edit key whose physical key is also an enabled system shortcut: its name (as
    /// SessionsCEF.Page.edit takes it), or nil. On Dvorak, Z sits on the key of / , so ⇧⌘Z is
    /// also ⇧⌘/ (Show Help menu). macOS and Chrome match system shortcuts by key code: Chrome's
    /// view then refuses the key (it never reaches the page) and the Edit menu does not take it
    /// either, so Redo did nothing. The browser does these itself (BrowserKeys).
    static func editKeyTakenBySystem(_ e: NSEvent) -> String? {
        let m = e.modifierFlags.intersection([.command, .shift, .option, .control])
        let edit: String?
        switch (m, e.charactersIgnoringModifiers?.lowercased()) {
        case (.command, "c"): edit = "copy"
        case (.command, "x"): edit = "cut"
        case (.command, "v"): edit = "paste"
        case (.command, "a"): edit = "selectAll"
        case (.command, "z"): edit = "undo"
        case ([.command, .shift], "z"): edit = "redo"
        case ([.command, .shift, .option], "v"): edit = "pasteAsPlainText"
        default: edit = nil
        }
        guard let edit else { return nil }
        var carbon = 0
        if m.contains(.command) { carbon |= cmdKey }
        if m.contains(.shift) { carbon |= shiftKey }
        if m.contains(.option) { carbon |= optionKey }
        if m.contains(.control) { carbon |= controlKey }
        return systemShortcuts.contains(where: { $0.code == Int(e.keyCode) && $0.mods == carbon }) ? edit : nil
    }
    /// The enabled system shortcuts (key code, Carbon modifiers), read once a minute at most.
    private static var systemShortcuts: [(code: Int, mods: Int)] {
        if let c = shortcutsCache, Date().timeIntervalSince(c.at) < 60 { return c.list }
        var out: Unmanaged<CFArray>?
        var list: [(code: Int, mods: Int)] = []
        if CopySymbolicHotKeys(&out) == noErr, let a = out?.takeRetainedValue() as? [[String: Any]] {
            for d in a where d[kHISymbolicHotKeyEnabled as String] as? Bool ?? false {
                if let c = d[kHISymbolicHotKeyCode as String] as? Int, let m = d[kHISymbolicHotKeyModifiers as String] as? Int {
                    list.append((c, m & (cmdKey | shiftKey | optionKey | controlKey)))
                }
            }
        }
        shortcutsCache = (Date(), list)
        return list
    }
    private static var shortcutsCache: (at: Date, list: [(code: Int, mods: Int)])?

    /// For a test copy on a locked screen only (no app is in front there, so NSApp has no key and no
    /// main window, and Ghostty then takes every key as an app key): NSApp says this window is its
    /// key and main window, the window says it is key, and a key equivalent goes to this window's
    /// views before the menu, as when the app is in front (AppKit skips the views when it has no
    /// key window of its own).
    static func pretendKeyWindow(_ w: NSWindow) {
        pretendWindow = w
        guard !pretending else { return }
        pretending = true
        typealias Getter = @convention(c) (AnyObject, Selector) -> NSWindow?
        for sel in [#selector(getter: NSApplication.keyWindow), #selector(getter: NSApplication.mainWindow)] {
            guard let m = class_getInstanceMethod(NSApplication.self, sel) else { continue }
            let old = unsafeBitCast(method_getImplementation(m), to: Getter.self)
            let block: @convention(block) (AnyObject) -> NSWindow? = { app in pretendWindow ?? old(app, sel) }
            method_setImplementation(m, imp_implementationWithBlock(block))
        }
        // The window says it is the key window too (Chrome's view takes ⌘ keys only in the key window).
        typealias IsKey = @convention(c) (AnyObject, Selector) -> Bool
        let isKeySel = #selector(getter: NSWindow.isKeyWindow)
        if let m = class_getInstanceMethod(NSWindow.self, isKeySel) {
            let old = unsafeBitCast(method_getImplementation(m), to: IsKey.self)
            let block: @convention(block) (AnyObject) -> Bool = { win in (win === pretendWindow) || old(win, isKeySel) }
            method_setImplementation(m, imp_implementationWithBlock(block))
        }
        typealias Handle = @convention(c) (AnyObject, Selector, NSEvent) -> Bool
        let sel = Selector(("_handleKeyEquivalent:"))
        guard let m = class_getInstanceMethod(NSApplication.self, sel) else { return }
        let old = unsafeBitCast(method_getImplementation(m), to: Handle.self)
        let block: @convention(block) (AnyObject, NSEvent) -> Bool = { app, e in
            let took = pretendWindow?.performKeyEquivalent(with: e) ?? false
            let menu = took ? false : old(app, sel, e)
            MainActor.assumeIsolated { trace.append("\(e.charactersIgnoringModifiers ?? "") views:\(took) rest:\(menu)"); if trace.count > 40 { trace.removeFirst() } }
            return took || menu
        }
        method_setImplementation(m, imp_implementationWithBlock(block))
    }
    nonisolated(unsafe) private static weak var pretendWindow: NSWindow?
    /// For checks: each key equivalent in pretend mode, and who took it (the window's views, or
    /// AppKit's own pass: the menu).
    static var trace: [String] = []
    private static var pretending = false

    /// AppKit's characters for keys that type no character (arrows, Home, End …).
    private static let functionKeys: [UInt16: Int] = [
        123: NSLeftArrowFunctionKey, 124: NSRightArrowFunctionKey, 125: NSDownArrowFunctionKey, 126: NSUpArrowFunctionKey,
        115: NSHomeFunctionKey, 119: NSEndFunctionKey, 116: NSPageUpFunctionKey, 121: NSPageDownFunctionKey, 117: NSDeleteFunctionKey,
    ]

    /// The characters a key types on the current layout: with these modifiers, and with Shift only
    /// (AppKit's characters and charactersIgnoringModifiers).
    static func characters(_ code: UInt16, _ mods: NSEvent.ModifierFlags) -> (String, String) {
        if let f = functionKeys[code], let u = UnicodeScalar(f) { return (String(Character(u)), String(Character(u))) }
        if code == 48, mods.contains(.shift) { return ("\u{19}", "\u{19}") }   // ⇧⇥ is back tab
        if code == 51 { return ("\u{7f}", "\u{7f}") }   // ⌫ (the layout gives 0x08; AppKit says 0x7F, the key bindings' key)
        guard let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let p = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return ("", "") }
        let data = Unmanaged<CFData>.fromOpaque(p).takeUnretainedValue() as Data
        func translate(_ m: NSEvent.ModifierFlags) -> String {
            var carbon: UInt32 = 0
            if m.contains(.shift) { carbon |= UInt32(shiftKey >> 8) }
            if m.contains(.option) { carbon |= UInt32(optionKey >> 8) }
            if m.contains(.control) { carbon |= UInt32(controlKey >> 8) }
            if m.contains(.command) { carbon |= UInt32(cmdKey >> 8) }
            var dead: UInt32 = 0
            var length = 0
            var buf = [UniChar](repeating: 0, count: 4)
            let status = data.withUnsafeBytes { raw -> OSStatus in
                guard let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return -1 }
                return UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), carbon, UInt32(LMGetKbdType()),
                                      OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, buf.count, &length, &buf)
            }
            return status == noErr ? String(utf16CodeUnits: buf, count: length) : ""
        }
        // AppKit's characters leave ⌘ out (⇧⌘Z types "Z", ⌥⌘K types "˚").
        return (translate(mods.subtracting(.command)), translate(mods.intersection(.shift)))
    }

    /// Key down and key up events for one key, for a window.
    static func events(code: UInt16, mods: NSEvent.ModifierFlags, window: NSWindow?) -> [NSEvent] {
        // ⌘ ⇧ ⌥ ⌃ alone: FlagsChanged events (pressed, let go), as the keyboard sends them. Such an
        // event has no characters: asking for them throws (Chrome tabs did, and the app ended).
        if (54...63).contains(code) {
            return [mods, []].compactMap { m in
                NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: m, timestamp: ProcessInfo.processInfo.systemUptime,
                                 windowNumber: window?.windowNumber ?? 0, context: nil, characters: "",
                                 charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)
            }
        }
        let (chars, unmod) = characters(code, mods)
        return [NSEvent.EventType.keyDown, .keyUp].compactMap { type in
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                             windowNumber: window?.windowNumber ?? 0, context: nil, characters: chars,
                             charactersIgnoringModifiers: unmod, isARepeat: false, keyCode: code)
        }
    }

    /// Modifiers from CGEventFlags (as keypost --char prints them).
    static func modifiers(cgFlags: UInt64) -> NSEvent.ModifierFlags {
        let f = CGEventFlags(rawValue: cgFlags)
        var m: NSEvent.ModifierFlags = []
        if f.contains(.maskCommand) { m.insert(.command) }
        if f.contains(.maskShift) { m.insert(.shift) }
        if f.contains(.maskAlternate) { m.insert(.option) }
        if f.contains(.maskControl) { m.insert(.control) }
        if f.contains(.maskSecondaryFn) { m.insert(.function) }
        if f.contains(.maskNumericPad) { m.insert(.numericPad) }
        return m
    }
}
