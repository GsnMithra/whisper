import AppKit
import Carbon.HIToolbox
import CoreGraphics

/// Real mouse and keyboard input for Cursor, as if the user did it: clicks, drags, scrolls, typing and shortcuts.
/// Every event is tagged so Whisper's own key listener can tell Cursor's keystrokes from the user's.
enum CursorHands {
    /// Marks Cursor's synthetic events (eventSourceUserData), so Esc pressed *by Cursor* doesn't cancel Cursor.
    static let marker: Int64 = 0x5749_5350 // "WISP"

    private static let source: CGEventSource? = {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.userData = marker
        return source
    }()

    static var pointer: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    // MARK: Mouse

    enum Button { case left, right, middle }

    static func move(to point: CGPoint) {
        post(mouse: .mouseMoved, at: point, button: .left)
    }

    /// `count` 2 or 3 sends a real double or triple click (the click state the app sees goes 1, 2, 3).
    static func click(at point: CGPoint, button: Button = .left, count: Int = 1, flags: CGEventFlags = []) async {
        move(to: point)
        try? await Task.sleep(nanoseconds: 25_000_000) // let hover states catch up, as a person's click would
        let (down, up): (CGEventType, CGEventType) = {
            switch button {
            case .left: return (.leftMouseDown, .leftMouseUp)
            case .right: return (.rightMouseDown, .rightMouseUp)
            case .middle: return (.otherMouseDown, .otherMouseUp)
            }
        }()
        for state in 1...max(1, min(count, 3)) {
            post(mouse: down, at: point, button: button, clickState: state, flags: flags)
            try? await Task.sleep(nanoseconds: 12_000_000)
            post(mouse: up, at: point, button: button, clickState: state, flags: flags)
            if state < count { try? await Task.sleep(nanoseconds: 60_000_000) }
        }
    }

    static func mouseDown(at point: CGPoint) { post(mouse: .leftMouseDown, at: point, button: .left) }
    static func mouseUp(at point: CGPoint) { post(mouse: .leftMouseUp, at: point, button: .left) }

    /// Press, glide in small steps (so apps see a real drag), release.
    static func drag(from start: CGPoint, to end: CGPoint, flags: CGEventFlags = [], duration: TimeInterval = 0.45) async {
        move(to: start)
        try? await Task.sleep(nanoseconds: 40_000_000)
        post(mouse: .leftMouseDown, at: start, button: .left, flags: flags)
        try? await Task.sleep(nanoseconds: 60_000_000)
        let steps = max(8, Int(duration * 60))
        for step in 1...steps {
            let t = Double(step) / Double(steps)
            let eased = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
            let point = CGPoint(x: start.x + (end.x - start.x) * eased, y: start.y + (end.y - start.y) * eased)
            post(mouse: .leftMouseDragged, at: point, button: .left, flags: flags)
            try? await Task.sleep(nanoseconds: UInt64(duration / Double(steps) * 1_000_000_000))
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        post(mouse: .leftMouseUp, at: end, button: .left, flags: flags)
    }

    /// `amount` is in wheel clicks; each is sent as a few lines, like a mouse wheel notch.
    static func scroll(at point: CGPoint?, direction: String, amount: Int, flags: CGEventFlags = []) async {
        if let point {
            move(to: point)
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        let clicks = max(1, min(amount, 30))
        for _ in 0..<clicks {
            var dy: Int32 = 0, dx: Int32 = 0
            switch direction.lowercased() {
            case "up": dy = 3
            case "down": dy = -3
            case "left": dx = 3
            case "right": dx = -3
            default: dy = -3
            }
            let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)
            event?.flags = flags
            event?.setIntegerValueField(.eventSourceUserData, value: marker)
            event?.post(tap: .cghidEventTap)
            try? await Task.sleep(nanoseconds: 16_000_000)
        }
    }

    private static func post(mouse type: CGEventType, at point: CGPoint, button: Button, clickState: Int = 1,
                             flags: CGEventFlags = []) {
        let cgButton: CGMouseButton = button == .right ? .right : button == .middle ? .center : .left
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
                                  mouseButton: cgButton) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        event.setIntegerValueField(.eventSourceUserData, value: marker)
        if !flags.isEmpty { event.flags = flags }
        event.post(tap: .cghidEventTap)
    }

    // MARK: Keyboard

    /// Types `text` at the focus. Short text is typed key by key; long text is pasted, which is instant and
    /// can't drop characters, and the clipboard is put back afterwards.
    static func type(_ text: String) async {
        guard !text.isEmpty else { return }
        if text.count > 80 {
            await paste(text)
            return
        }
        let lines = text.components(separatedBy: "\n")
        for (index, line) in lines.enumerated() {
            var units = Array(line.utf16)
            while !units.isEmpty {
                let chunk = Array(units.prefix(12))
                units.removeFirst(chunk.count)
                for down in [true, false] {
                    guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                    event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                    event.setIntegerValueField(.eventSourceUserData, value: marker)
                    event.post(tap: .cghidEventTap)
                }
                try? await Task.sleep(nanoseconds: 9_000_000)
            }
            if index < lines.count - 1 {
                press(keyCode: CGKeyCode(kVK_Return), flags: [])
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
    }

    private static func paste(_ text: String) async {
        let pasteboard = NSPasteboard.general
        let saved = pasteboard.pasteboardItems?.map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        } ?? []
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        let ours = pasteboard.changeCount
        press(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
        try? await Task.sleep(nanoseconds: 400_000_000)
        if pasteboard.changeCount == ours {
            pasteboard.clearContents()
            if !saved.isEmpty { pasteboard.writeObjects(saved) }
        }
    }

    /// A key or combination in the computer-use style: "Return", "ctrl+s", "super+shift+4", "alt+Tab".
    /// Returns false when a key name isn't known.
    @discardableResult
    static func key(_ combo: String, repeat count: Int = 1) async -> Bool {
        guard let parsed = parse(combo) else { return false }
        for index in 0..<max(1, min(count, 100)) {
            switch parsed.key {
            case .code(let code): press(keyCode: code, flags: parsed.flags)
            case .character(let character): pressCharacter(character, flags: parsed.flags)
            }
            if index < count - 1 { try? await Task.sleep(nanoseconds: 30_000_000) }
        }
        return true
    }

    static func hold(_ combo: String, seconds: Double) async -> Bool {
        guard let parsed = parse(combo), case .code(let code) = parsed.key else { return false }
        postKey(code, down: true, flags: parsed.flags)
        try? await Task.sleep(nanoseconds: UInt64(min(max(seconds, 0), 10) * 1_000_000_000))
        postKey(code, down: false, flags: parsed.flags)
        return true
    }

    /// Modifier names used for clicks and scrolls ("shift", "ctrl+alt", "super").
    static func flags(_ text: String?) -> CGEventFlags {
        guard let text, !text.isEmpty else { return [] }
        var flags: CGEventFlags = []
        for part in text.lowercased().split(whereSeparator: { $0 == "+" || $0 == " " }) {
            if let flag = modifier(String(part)) { flags.insert(flag) }
        }
        return flags
    }

    private enum Key { case code(CGKeyCode), character(String) }

    private static func parse(_ combo: String) -> (key: Key, flags: CGEventFlags)? {
        var parts = combo.split(separator: "+", omittingEmptySubsequences: false).map { String($0).trimmed }
        // "ctrl++" means ctrl and the plus key.
        if combo.hasSuffix("++") { parts = Array(parts.dropLast(2)) + ["+"] }
        guard let last = parts.last, !last.isEmpty else { return nil }
        var flags: CGEventFlags = []
        for part in parts.dropLast() {
            guard let flag = modifier(part.lowercased()) else { return nil }
            flags.insert(flag)
        }
        if let code = keyCodes[last.lowercased()] { return (.code(code), flags) }
        if let flag = modifier(last.lowercased()) {
            // A lone modifier press ("shift"): send it as its own key.
            let codes: [CGEventFlags.RawValue: Int] = [CGEventFlags.maskShift.rawValue: kVK_Shift,
                                                      CGEventFlags.maskControl.rawValue: kVK_Control,
                                                      CGEventFlags.maskAlternate.rawValue: kVK_Option,
                                                      CGEventFlags.maskCommand.rawValue: kVK_Command]
            if let code = codes[flag.rawValue] { return (.code(CGKeyCode(code)), flags) }
        }
        if last.count == 1, let code = keyCodes[last.lowercased()] { return (.code(code), flags) }
        if last.count == 1 { return (.character(last), flags) }
        return nil
    }

    private static func modifier(_ name: String) -> CGEventFlags? {
        switch name {
        case "ctrl", "control", "ctl": return .maskControl
        case "shift": return .maskShift
        case "alt", "option", "opt": return .maskAlternate
        case "super", "cmd", "command", "meta", "win", "windows": return .maskCommand
        case "fn", "function": return .maskSecondaryFn
        default: return nil
        }
    }

    private static func press(keyCode: CGKeyCode, flags: CGEventFlags) {
        postKey(keyCode, down: true, flags: flags)
        postKey(keyCode, down: false, flags: flags)
    }

    private static func postKey(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        // Arrow and function keys carry these flags when a person presses them; some apps check.
        var all = flags
        if (123...126).contains(Int(code)) { all.insert(.maskNumericPad); all.insert(.maskSecondaryFn) }
        if [115, 116, 117, 119, 121].contains(Int(code)) || functionKeys.contains(code) { all.insert(.maskSecondaryFn) }
        event.flags = all
        event.setIntegerValueField(.eventSourceUserData, value: marker)
        event.post(tap: .cghidEventTap)
    }

    /// A character with no key on a US layout ("é", "?"), typed as text with the requested modifiers.
    private static func pressCharacter(_ character: String, flags: CGEventFlags) {
        let units = Array(character.utf16)
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: marker)
            event.post(tap: .cghidEventTap)
        }
    }

    private static let functionKeys: Set<CGKeyCode> = Set([kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8,
                                                            kVK_F9, kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15,
                                                            kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20].map { CGKeyCode($0) })

    /// Key names (xdotool style, plus the usual Mac names) → US-layout virtual key codes.
    private static let keyCodes: [String: CGKeyCode] = {
        var map: [String: Int] = [
            "return": kVK_Return, "enter": kVK_Return, "kp_enter": kVK_ANSI_KeypadEnter,
            "tab": kVK_Tab, "space": kVK_Space, " ": kVK_Space,
            "backspace": kVK_Delete, "delete": kVK_ForwardDelete, "forwarddelete": kVK_ForwardDelete, "del": kVK_ForwardDelete,
            "escape": kVK_Escape, "esc": kVK_Escape,
            "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
            "arrowup": kVK_UpArrow, "arrowdown": kVK_DownArrow, "arrowleft": kVK_LeftArrow, "arrowright": kVK_RightArrow,
            "home": kVK_Home, "end": kVK_End,
            "page_up": kVK_PageUp, "pageup": kVK_PageUp, "prior": kVK_PageUp,
            "page_down": kVK_PageDown, "pagedown": kVK_PageDown, "next": kVK_PageDown,
            "capslock": kVK_CapsLock, "caps_lock": kVK_CapsLock, "help": kVK_Help,
            "minus": kVK_ANSI_Minus, "-": kVK_ANSI_Minus, "equal": kVK_ANSI_Equal, "=": kVK_ANSI_Equal,
            "bracketleft": kVK_ANSI_LeftBracket, "[": kVK_ANSI_LeftBracket,
            "bracketright": kVK_ANSI_RightBracket, "]": kVK_ANSI_RightBracket,
            "semicolon": kVK_ANSI_Semicolon, ";": kVK_ANSI_Semicolon, "apostrophe": kVK_ANSI_Quote, "'": kVK_ANSI_Quote,
            "grave": kVK_ANSI_Grave, "`": kVK_ANSI_Grave, "comma": kVK_ANSI_Comma, ",": kVK_ANSI_Comma,
            "period": kVK_ANSI_Period, ".": kVK_ANSI_Period, "slash": kVK_ANSI_Slash, "/": kVK_ANSI_Slash,
            "backslash": kVK_ANSI_Backslash, "\\": kVK_ANSI_Backslash,
            "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6, "f7": kVK_F7,
            "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12, "f13": kVK_F13,
            "f14": kVK_F14, "f15": kVK_F15, "f16": kVK_F16, "f17": kVK_F17, "f18": kVK_F18, "f19": kVK_F19,
            "f20": kVK_F20,
        ]
        let letters: [Character: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
            "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
            "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z, "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
            "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        ]
        for (character, code) in letters { map[String(character)] = code }
        return map.mapValues { CGKeyCode($0) }
    }()
}
