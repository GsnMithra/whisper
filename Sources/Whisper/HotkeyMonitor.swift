import Cocoa

/// Watches the fn (Globe) key system-wide with a CGEvent tap. Needs Accessibility permission.
final class HotkeyMonitor {
    var onFnDown: (() -> Void)?
    var onFnUp: (() -> Void)?
    /// Space pressed while fn is held. Return true to swallow the keystroke.
    var onSpaceWhileFnHeld: (() -> Bool)?
    var onOtherKeyWhileFnHeld: (() -> Void)?
    /// Esc pressed. Return true to swallow the keystroke.
    var onEscape: (() -> Bool)?
    /// fn and Control held together (in either order): Cursor instead of dictation. Ends when fn is released.
    var onComboDown: (() -> Void)?
    var onComboUp: (() -> Void)?
    /// Whether fn + Control should go to `onComboDown` at all (Cursor turned on).
    var comboEnabled: (() -> Bool)?

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var fnHeld = false
    private var controlHeld = false
    private var comboHeld = false
    private var releasePoll: Timer?

    var isRunning: Bool { tap != nil }

    private static let fnKeyCode: Int64 = 63      // kVK_Function
    private static let globeKeyCode: Int64 = 179  // reported by some Globe keyboards
    private static let spaceKeyCode: Int64 = 49
    private static let escapeKeyCode: Int64 = 53
    private static let controlKeyCodes: Set<Int64> = [59, 62] // kVK_Control, kVK_RightControl
    /// Keystrokes Cursor itself types carry this mark; they must never look like the user's hotkeys.
    static let syntheticMarker: Int64 = 0x5749_5350

    func start() -> Bool {
        if tap != nil { return true }
        let mask: CGEventMask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
            return monitor.handle(type: type, event: event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            return false
        }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    // Runs on the main run loop.
    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }

        case .flagsChanged:
            if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticMarker { break }
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            if Self.controlKeyCodes.contains(code) {
                let down = event.flags.contains(.maskControl)
                guard down != controlHeld else { break }
                controlHeld = down
                // Control joining a held fn turns dictation into Cursor.
                if down, fnHeld, !comboHeld, comboEnabled?() == true {
                    comboHeld = true
                    let callback = onComboDown
                    DispatchQueue.main.async { callback?() }
                }
                break
            }
            guard code == Self.fnKeyCode || code == Self.globeKeyCode else { break }
            let down = event.flags.contains(.maskSecondaryFn)
            guard down != fnHeld else { break }
            fnHeld = down
            if down {
                // If the hardware modifier state shows fn as held, it's safe to poll it as a backup
                // for a missed key-up (event taps go quiet while a password field has secure input).
                if CGEventSource.flagsState(.hidSystemState).contains(.maskSecondaryFn) { startReleasePoll() }
                controlHeld = event.flags.contains(.maskControl)
                if controlHeld, comboEnabled?() == true {
                    comboHeld = true
                    let callback = onComboDown
                    DispatchQueue.main.async { callback?() }
                } else {
                    let callback = onFnDown
                    DispatchQueue.main.async { callback?() }
                }
            } else {
                stopReleasePoll()
                fnReleased()
            }

        case .keyDown:
            if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticMarker { break }
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            if code == Self.escapeKeyCode, onEscape?() == true { return nil }
            if fnHeld {
                if code == Self.spaceKeyCode {
                    if onSpaceWhileFnHeld?() == true { return nil }
                } else if code != Self.escapeKeyCode {
                    let callback = onOtherKeyWhileFnHeld
                    DispatchQueue.main.async { callback?() }
                }
            }

        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }

    /// fn let go: ends Cursor's push-to-talk if fn + Control started it, else dictation's.
    private func fnReleased() {
        if comboHeld {
            comboHeld = false
            let callback = onComboUp
            DispatchQueue.main.async { callback?() }
        } else {
            let callback = onFnUp
            DispatchQueue.main.async { callback?() }
        }
    }

    private func startReleasePoll() {
        stopReleasePoll()
        releasePoll = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, self.fnHeld else { self?.stopReleasePoll(); return }
            if !CGEventSource.flagsState(.hidSystemState).contains(.maskSecondaryFn) {
                self.fnHeld = false
                self.stopReleasePoll()
                self.fnReleased()
            }
        }
    }

    private func stopReleasePoll() {
        releasePoll?.invalidate()
        releasePoll = nil
    }
}
