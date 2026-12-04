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

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var fnHeld = false
    private var releasePoll: Timer?

    var isRunning: Bool { tap != nil }

    private static let fnKeyCode: Int64 = 63      // kVK_Function
    private static let globeKeyCode: Int64 = 179  // reported by some Globe keyboards
    private static let spaceKeyCode: Int64 = 49
    private static let escapeKeyCode: Int64 = 53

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
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            guard code == Self.fnKeyCode || code == Self.globeKeyCode else { break }
            let down = event.flags.contains(.maskSecondaryFn)
            guard down != fnHeld else { break }
            fnHeld = down
            if down {
                // If the hardware modifier state shows fn as held, it's safe to poll it as a backup
                // for a missed key-up (event taps go quiet while a password field has secure input).
                if CGEventSource.flagsState(.hidSystemState).contains(.maskSecondaryFn) { startReleasePoll() }
                let callback = onFnDown
                DispatchQueue.main.async { callback?() }
            } else {
                stopReleasePoll()
                let callback = onFnUp
                DispatchQueue.main.async { callback?() }
            }

        case .keyDown:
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

    private func startReleasePoll() {
        stopReleasePoll()
        releasePoll = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, self.fnHeld else { self?.stopReleasePoll(); return }
            if !CGEventSource.flagsState(.hidSystemState).contains(.maskSecondaryFn) {
                self.fnHeld = false
                self.stopReleasePoll()
                self.onFnUp?()
            }
        }
    }

    private func stopReleasePoll() {
        releasePoll?.invalidate()
        releasePoll = nil
    }
}
