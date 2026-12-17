import ApplicationServices
import AVFoundation
import Cocoa

// MARK: - What's around the cursor when dictation starts

struct DictationContext {
    var appName: String?
    var bundleID: String?
    var windowTitle: String?
    var beforeText: String?
    var selectedText: String?
    var afterText: String?
    var isSecureField = false

    var category: AppCategory { AppCategory.classify(bundleID: bundleID, windowTitle: windowTitle) }
}

enum ContextReader {
    /// Reads the frontmost app and, when allowed, the text around the cursor through the Accessibility API.
    /// Best effort: many apps expose little or nothing, which is fine.
    static func capture(includeText: Bool) -> DictationContext {
        var context = DictationContext()
        guard let app = NSWorkspace.shared.frontmostApplication else { return context }
        context.appName = app.localizedName
        context.bundleID = app.bundleIdentifier
        guard AXIsProcessTrusted() else { return context }

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.25)
        if let window = element(appElement, kAXFocusedWindowAttribute) {
            context.windowTitle = string(window, kAXTitleAttribute)
        }
        guard let focused = element(appElement, kAXFocusedUIElementAttribute) else { return context }
        if string(focused, kAXSubroleAttribute) == kAXSecureTextFieldSubrole {
            context.isSecureField = true // never read password fields
            return context
        }
        guard includeText else { return context }

        context.selectedText = string(focused, kAXSelectedTextAttribute)
        guard let value = string(focused, kAXValueAttribute) else { return context }
        let text = value as NSString
        var range = CFRange(location: text.length, length: 0)
        if let rangeValue = axValue(focused, kAXSelectedTextRangeAttribute), AXValueGetType(rangeValue) == .cfRange {
            AXValueGetValue(rangeValue, .cfRange, &range)
        }
        let cursor = min(max(range.location, 0), text.length)
        let selectionEnd = min(cursor + max(range.length, 0), text.length)
        let start = max(0, cursor - 2000)
        context.beforeText = text.substring(with: NSRange(location: start, length: cursor - start))
        context.afterText = text.substring(with: NSRange(location: selectionEnd, length: min(600, text.length - selectionEnd)))
        return context
    }

    private static func copy(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    private static func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = copy(element, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func axValue(_ element: AXUIElement, _ attribute: String) -> AXValue? {
        guard let value = copy(element, attribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return (value as! AXValue)
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        copy(element, attribute) as? String
    }
}

// MARK: - Putting text into the focused app

enum Paster {
    /// Copies `text` to the clipboard and, if allowed, presses ⌘V in the frontmost app.
    /// Returns true when a paste keystroke was sent.
    @discardableResult
    static func insert(_ text: String, autoPaste: Bool, restoreClipboard: Bool) -> Bool {
        let pasteboard = NSPasteboard.general
        let saved = restoreClipboard ? snapshot(pasteboard) : nil
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        if restoreClipboard {
            // Tells clipboard managers this entry is temporary.
            pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        }
        let ourChange = pasteboard.changeCount
        guard autoPaste, AXIsProcessTrusted() else { return false }

        sendCommandV()
        if let saved {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                guard pasteboard.changeCount == ourChange else { return } // user copied something new
                restore(saved, to: pasteboard)
            }
        }
        return true
    }

    private static func sendCommandV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let vKey: CGKeyCode = 9
        let down = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    private static func snapshot(_ pasteboard: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (pasteboard.pasteboardItems ?? []).map { item in
            var entry: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) { entry[type] = data }
            }
            return entry
        }
    }

    private static func restore(_ items: [[NSPasteboard.PasteboardType: Data]], to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !items.isEmpty else { return }
        let restored = items.map { entry -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in entry { item.setData(data, forType: type) }
            return item
        }
        pasteboard.writeObjects(restored)
    }
}

// MARK: - Permissions

enum Permissions {
    enum Pane { case accessibility, microphone, keyboard, screenRecording, automation }

    /// Screenshots only (`--render-dashboard` with WHISPER_SNAPSHOT_READY=1): show everything as allowed.
    static var showAsGranted = false

    static var accessibility: Bool { showAsGranted || AXIsProcessTrusted() }

    static func promptAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// Screen Recording, which Cursor needs to see the screen.
    static var screenRecording: Bool { showAsGranted || CGPreflightScreenCaptureAccess() }

    static var microphone: AVAuthorizationStatus {
        showAsGranted ? .authorized : AVCaptureDevice.authorizationStatus(for: .audio)
    }

    static func requestMicrophone(_ completion: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async { completion(granted) }
        }
    }

    /// Keyboard ▸ "Press 🌐 key to": 0 = Do Nothing, 1 = Change Input Source, 2 = Emoji & Symbols, 3 = Dictation.
    static var fnKeyUsage: Int? {
        if showAsGranted { return 0 }
        let domain = "com.apple.HIToolbox" as CFString
        CFPreferencesAppSynchronize(domain)
        return CFPreferencesCopyAppValue("AppleFnUsageType" as CFString, domain) as? Int
    }

    static func open(_ pane: Pane) {
        let address: String
        switch pane {
        case .accessibility: address = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case .microphone: address = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        case .keyboard: address = "x-apple.systempreferences:com.apple.Keyboard-Settings.extension"
        case .screenRecording: address = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        case .automation: address = "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
        }
        if let url = URL(string: address) { NSWorkspace.shared.open(url) }
    }
}
