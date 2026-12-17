import AppKit
import ApplicationServices

/// Where Cursor's reply plays out, in the order the model wrote it: words, drawings, pointing and actions. Speech
/// never holds up actions (Cursor talks while it works), but a drawing waits for the words before it so the
/// narration lines up. Drawing calls answer the model at once, so it keeps writing while the picture is traced;
/// everything else answers when it has actually happened.
@MainActor
final class CursorStage {
    let display: CursorDisplay
    private let overlay: CursorOverlayController
    private let voice: CursorVoice
    private let canAct: Bool
    private var tail: Task<Void, Never>?
    private var lastReal: Task<Void, Never>?
    private var tasks: [Task<Void, Never>] = []
    private var calls: [CursorCall] = []
    private var results: [String: CursorResult] = [:]
    private var failed = false
    private var cancelled = false
    private var lastAction = Date.distantPast
    private var stopWaiting: (() -> Void)?
    /// Draw steps already playing while their call was still streaming in, by call id.
    private var streamed: [String: Int] = [:]
    /// Words the model wrote outside a drawing this response, held until it's clear whether it drew instead. An
    /// answer that draws talks through its steps' own short lines, so free prose alongside it is dropped.
    private var held = ""
    /// Whether anything was drawn this turn.
    private(set) var drew = false

    /// Where the user's own pointer was before Cursor first had to move it, and where Cursor left it.
    private(set) var userPointer: CGPoint?
    private(set) var pointerWeLeft: CGPoint?

    /// Where the user was when they asked: handed to helpers along with their tasks.
    var focus: CursorFocus?

    init(display: CursorDisplay, overlay: CursorOverlayController, voice: CursorVoice, canAct: Bool) {
        self.display = display
        self.overlay = overlay
        self.voice = voice
        self.canAct = canAct
    }

    // MARK: Queue

    /// Says something now (after whatever is queued).
    func say(_ text: String) {
        schedule { [voice] in voice.say(text) }
    }

    /// Model text as it streams in: kept back until the response shows whether it drew.
    func hold(_ text: String) {
        held += text
    }

    /// What the model wrote outside any drawing in this response (cleared as it's taken).
    func takeHeld() -> String {
        defer { held = "" }
        return held
    }

    /// At most two sentences (and forty words): what's said aloud is a line, not a lecture.
    static func brief(_ text: String) -> String {
        let clean = text.trimmed
        var sentences: [String] = []
        clean.enumerateSubstrings(in: clean.startIndex..., options: [.bySentences, .localized]) { sentence, _, _, stop in
            if let sentence = sentence?.trimmed, !sentence.isEmpty { sentences.append(sentence) }
            if sentences.count >= 2 { stop = true }
        }
        let joined = sentences.isEmpty ? clean : sentences.joined(separator: " ")
        let words = joined.split(separator: " ")
        return words.count > 40 ? words.prefix(40).joined(separator: " ") + "…" : joined
    }

    /// A step of a draw call that's still arriving: it plays now, in order, and isn't played again with the call.
    func enqueueStep(callID: String, index: Int, step: [String: Any]) {
        guard index == streamed[callID, default: 0] else { return }
        streamed[callID] = index + 1
        drew = true
        held = ""
        Log.info("Cursor: draw step \(index + 1) streamed")
        schedule { await self.present(CursorDrawSpec(json: step)) }
    }

    func enqueue(_ call: CursorCall) {
        Log.info("Cursor: \(call.name)")
        calls.append(call)
        if CursorTools.presentational.contains(call.name) {
            drew = true
            held = ""
            results[call.id] = CursorResult(call: call, text: "Shown to the user; it's playing now. Don't repeat or describe it.")
            let played = streamed.removeValue(forKey: call.id) ?? 0
            let listed = call.input["steps"] as? [[String: Any]] ?? []
            let all = CursorDrawSpec.steps(from: call.input)
            let direct = all.count - listed.count // a step given straight on the call rather than in steps
            for step in all.prefix(direct) + all.dropFirst(direct + played) {
                schedule { await self.present(CursorDrawSpec(json: step)) }
            }
        } else {
            // Words before an action narrate it ("Opening Safari"), so they're said, briefly.
            let narration = takeHeld().trimmed
            if !narration.isEmpty { say(Self.brief(narration)) }
            lastReal = schedule {
                self.results[call.id] = await self.run(call)
            }
        }
    }

    /// The results of this batch of calls, in order, once every call that needs one has run.
    func collect() async -> [CursorResult] {
        await lastReal?.value
        let batch = calls.map { call in
            results[call.id] ?? CursorResult(call: call, text: "Not executed: an earlier action in this turn failed.", isError: true)
        }
        calls = []
        results = [:]
        failed = false
        lastReal = nil
        return batch
    }

    /// Waits for everything queued to finish playing, words included.
    func finish() async {
        schedule { [voice] in voice.flush() }
        await tail?.value
        await voice.idle()
    }

    func cancel() {
        cancelled = true
        stopWaiting?()
        tasks.forEach { $0.cancel() }
        tasks = []
    }

    @discardableResult
    private func schedule(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            guard !self.cancelled, !Task.isCancelled else { return }
            await work()
        }
        tail = task
        tasks.removeAll { $0.isCancelled }
        tasks.append(task)
        if tasks.count > 400 { tasks.removeFirst(tasks.count - 400) }
        return task
    }

    // MARK: Drawing

    private func present(_ spec: CursorDrawSpec) async {
        guard !spec.shapes.isEmpty || spec.say != nil || spec.clear || !spec.erase.isEmpty || !spec.moves.isEmpty else { return }
        await voice.idle()
        guard !cancelled else { return }
        if let say = spec.say {
            overlay.set(.speaking)
            voice.line(Self.brief(say))
        }
        let started = Date()
        let duration = overlay.draw(spec)
        await voice.idle()
        let left = duration - Date().timeIntervalSince(started)
        if left > 0 { try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000)) }
    }

    // MARK: Actions

    private func run(_ call: CursorCall) async -> CursorResult {
        if failed { return CursorResult(call: call, text: "Not executed: an earlier action in this turn failed.", isError: true) }
        // Clicks go through the board to the app: the model can't see the board in its screenshots.
        let acting = CursorTools.actingMembers.contains(call.name)
        if acting { overlay.passThrough(true) }
        defer { if acting { overlay.passThrough(false) } }
        do {
            let (text, image) = try await perform(call)
            return CursorResult(call: call, text: text, image: image)
        } catch {
            if call.toolset != nil || CursorTools.actingMembers.contains(call.name) { failed = true }
            Log.error("Cursor: \(call.name) failed: \(error.localizedDescription)")
            return CursorResult(call: call, text: error.localizedDescription, isError: true)
        }
    }

    private func perform(_ call: CursorCall) async throws -> (String, CursorScreenshot?) {
        let input = call.input
        if CursorTools.actingMembers.contains(call.name) || call.name == "applescript" {
            guard canAct else { throw APIError("Cursor isn't allowed to click or type on this Mac. Guide the user instead.") }
        }
        switch call.name {
        case "screenshot":
            await settle()
            return ("", try await CursorScreen.capture(display))

        case "zoom":
            guard let region = CursorJSON.rect(input["region"]), region.width > 1, region.height > 1 else {
                throw APIError("zoom needs a region [x0, y0, x1, y1].")
            }
            await settle()
            return ("", try await CursorScreen.zoom(display, region: region))

        case "cursor_position":
            let pixel = display.pixel(CursorHands.pointer)
            return ("(\(Int(pixel.x)), \(Int(pixel.y)))", nil)

        case "wait":
            let seconds = min(10, max(0, Double(CursorJSON.number(input["duration"]) ?? 1)))
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return ("OK", nil)

        case "left_click", "right_click", "middle_click", "double_click", "triple_click":
            let point = try target(input["coordinate"], optional: true) ?? CursorHands.pointer
            let flags = CursorHands.flags(input["text"] as? String)
            let count = call.name == "double_click" ? 2 : call.name == "triple_click" ? 3 : 1
            let button: CursorHands.Button = call.name == "right_click" ? .right : call.name == "middle_click" ? .middle : .left
            await arrive(at: point, label: count == 2 ? "Double-click" : button == .right ? "Right-click" : "Click")
            // A plain click on a button or menu item is pressed through Accessibility: your pointer stays put.
            if call.name == "left_click", flags.isEmpty, CursorAX.press(at: point) {
                overlay.ripple(at: point)
            } else {
                takePointer()
                await CursorHands.click(at: point, button: button, count: count, flags: flags)
                pointerWeLeft = point
                overlay.ripple(at: point, count: count)
            }
            lastAction = Date()
            return ("OK", nil)

        case "left_click_drag":
            guard let start = try target(input["start_coordinate"], optional: false),
                  let end = try target(input["coordinate"], optional: false) else { throw APIError("left_click_drag needs two points.") }
            await arrive(at: start, label: "Drag")
            takePointer()
            async let flight: Void = overlay.fly(to: end)
            await CursorHands.drag(from: start, to: end, flags: CursorHands.flags(input["text"] as? String))
            await flight
            pointerWeLeft = end
            lastAction = Date()
            return ("OK", nil)

        case "mouse_move":
            guard let point = try target(input["coordinate"], optional: false) else { throw APIError("mouse_move needs a coordinate.") }
            await arrive(at: point, label: "Hover")
            takePointer()
            CursorHands.move(to: point)
            pointerWeLeft = point
            lastAction = Date()
            return ("OK", nil)

        case "left_mouse_down", "left_mouse_up":
            takePointer()
            let point = CursorHands.pointer
            if call.name == "left_mouse_down" { CursorHands.mouseDown(at: point) } else { CursorHands.mouseUp(at: point) }
            pointerWeLeft = point
            lastAction = Date()
            return ("OK", nil)

        case "scroll":
            let point = try target(input["coordinate"], optional: true)
            let direction = (input["scroll_direction"] as? String ?? "down").lowercased()
            let amount = max(1, min(30, Int(CursorJSON.number(input["scroll_amount"]) ?? 3)))
            if let point { await arrive(at: point, label: "Scroll") } else { overlay.set(.acting("Scroll")) }
            if point != nil { takePointer() }
            await CursorHands.scroll(at: point, direction: direction, amount: amount, flags: CursorHands.flags(input["text"] as? String))
            if let point { pointerWeLeft = point }
            lastAction = Date()
            return ("OK", nil)

        case "type":
            guard let text = input["text"] as? String else { throw APIError("type needs text.") }
            guard !CursorAX.focusIsSecure() else {
                throw APIError("The keyboard focus is in a password field, and Cursor never types passwords. Ask the user to type it.")
            }
            overlay.set(.acting("Typing"))
            await CursorHands.type(text)
            lastAction = Date()
            return ("OK", nil)

        case "key":
            guard let combo = CursorJSON.string(input["text"]) else { throw APIError("key needs a key.") }
            overlay.set(.acting(Self.keyLabel(combo)))
            let times = max(1, min(50, Int(CursorJSON.number(input["repeat"]) ?? 1)))
            guard await CursorHands.key(combo, repeat: times) else { throw APIError("Unknown key \(combo).") }
            lastAction = Date()
            return ("OK", nil)

        case "hold_key":
            guard let combo = CursorJSON.string(input["text"]) else { throw APIError("hold_key needs a key.") }
            let seconds = min(10, max(0.05, Double(CursorJSON.number(input["duration"]) ?? 0.5)))
            overlay.set(.acting(Self.keyLabel(combo)))
            guard await CursorHands.hold(combo, seconds: seconds) else { throw APIError("Unknown key \(combo).") }
            lastAction = Date()
            return ("OK", nil)

        case "point_at":
            guard let x = CursorJSON.number(input["x"]), let y = CursorJSON.number(input["y"]) else {
                throw APIError("point_at needs x and y.")
            }
            let point = display.point(Double(x), Double(y))
            let label = CursorJSON.string(input["label"]) ?? "Here"
            let wait = CursorJSON.bool(input["wait_for_click"])
            await overlay.fly(to: point)
            guard wait else {
                overlay.set(.pointing(label))
                return ("Pointing at \(label).", nil)
            }
            overlay.set(.waiting(label))
            overlay.target(point)
            await voice.idle()
            let clicked = await waitForClick(timeout: 120)
            overlay.target(nil)
            guard let clicked else {
                if cancelled { throw CancellationError() }
                return ("The user didn't click within two minutes.", nil)
            }
            let pixel = display.pixel(clicked)
            overlay.set(.thinking)
            try await Task.sleep(nanoseconds: 450_000_000) // let the click land and the app redraw
            let shot = try await CursorScreen.capture(display)
            return ("The user clicked at (\(Int(pixel.x)), \(Int(pixel.y))). Here's the screen now.", shot)

        case "open":
            overlay.set(.acting("Opening"))
            let message = try await CursorApps.open(app: CursorJSON.string(input["app"]), url: CursorJSON.string(input["url"]),
                                                  file: CursorJSON.string(input["file"]))
            lastAction = Date()
            return (message, nil)

        case "applescript":
            guard let script = input["script"] as? String, !script.trimmed.isEmpty else { throw APIError("applescript needs a script.") }
            overlay.set(.acting("Working"))
            let output = try await CursorApps.appleScript(script)
            lastAction = Date()
            return (output, nil)

        case "calendar":
            overlay.set(.acting("Calendar"))
            return (try await CursorCalendar.handle(input), nil)

        case _ where CursorReach.toolNames.contains(call.name):
            overlay.set(.acting(call.name == "search_files" ? "Searching" : "Reading"))
            return (try await CursorReach.run(call.name, input), nil)

        case "delegate":
            overlay.set(.acting("Handing off"))
            return (CursorCrew.shared.delegate(input, from: focus), nil)

        case "controls":
            overlay.set(.acting("Looking"))
            return (try await CursorControls.list(display: display), nil)

        case "press":
            guard canAct else { throw APIError("Cursor isn't allowed to click or type on this Mac. Guide the user instead.") }
            overlay.set(.acting("Pressing"))
            let message = try await CursorControls.press(input)
            lastAction = Date()
            return (message, nil)

        case "schedule":
            guard canAct else { throw APIError("Cursor isn't allowed to act on this Mac, so it can't arm actions.") }
            overlay.set(.acting("Arming"))
            return (try CursorControls.arm(input), nil)

        default:
            throw APIError("Cursor has no tool called \(call.name).")
        }
    }

    /// A model coordinate (screenshot pixels) as a global screen point.
    private func target(_ any: Any?, optional: Bool) throws -> CGPoint? {
        guard let point = CursorJSON.point(any) else {
            if optional { return nil }
            throw APIError("Missing coordinate.")
        }
        return display.point(Double(point.x), Double(point.y))
    }

    private func arrive(at point: CGPoint, label: String) async {
        overlay.set(.acting(label))
        await overlay.fly(to: point)
    }

    private func takePointer() {
        if userPointer == nil { userPointer = CursorHands.pointer }
    }

    /// After an action, give the app a moment to redraw before looking.
    private func settle() async {
        let since = Date().timeIntervalSince(lastAction)
        if since < 0.4 { try? await Task.sleep(nanoseconds: UInt64((0.4 - since) * 1_000_000_000)) }
    }

    /// Waits for the user's own click (Cursor's synthetic clicks don't count). Returns where, or nil on timeout.
    private func waitForClick(timeout: TimeInterval) async -> CGPoint? {
        await withCheckedContinuation { (continuation: CheckedContinuation<CGPoint?, Never>) in
            var done = false
            var monitor: Any?
            let finish: (CGPoint?) -> Void = { point in
                guard !done else { return }
                done = true
                if let monitor { NSEvent.removeMonitor(monitor) }
                continuation.resume(returning: point)
            }
            monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
                guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != CursorHands.marker else { return }
                let location = event.cgEvent?.location ?? CursorHands.pointer
                DispatchQueue.main.async { finish(location) }
            }
            stopWaiting = { finish(nil) }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    private static func keyLabel(_ combo: String) -> String {
        let symbols = ["super": "⌘", "cmd": "⌘", "command": "⌘", "meta": "⌘", "ctrl": "⌃", "control": "⌃", "alt": "⌥",
                       "option": "⌥", "shift": "⇧", "return": "↩", "enter": "↩", "tab": "⇥", "escape": "Esc", "space": "Space",
                       "backspace": "⌫", "delete": "⌦", "up": "↑", "down": "↓", "left": "←", "right": "→"]
        let parts = combo.split(separator: "+").map { part -> String in
            symbols[part.lowercased()] ?? (part.count == 1 ? part.uppercased() : String(part))
        }
        return parts.joined()
    }
}

/// Clicking without moving the user's pointer: buttons, menu items, checkboxes and links can be pressed through
/// Accessibility directly, the way assistive tools do.
enum CursorAX {
    private static let pressable: Set<String> = [
        kAXButtonRole, kAXMenuItemRole, kAXMenuBarItemRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole,
        kAXDisclosureTriangleRole, kAXMenuButtonRole, "AXLink",
    ]

    static func press(at point: CGPoint) -> Bool {
        // Cursor's own overlay covers the screen, so ask the app whose window is actually under the point.
        guard let owner = appUnder(point) else { return false }
        let app = AXUIElementCreateApplication(owner)
        AXUIElementSetMessagingTimeout(app, 0.4)
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &found) == .success,
              let element = found else { return false }
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        guard pid != getpid() else { return false }
        AXUIElementSetMessagingTimeout(element, 0.4)
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success,
              let name = role as? String, pressable.contains(name) else { return false }
        var enabled: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &enabled) == .success, (enabled as? Bool) == false {
            return false
        }
        var actions: CFArray?
        guard AXUIElementCopyActionNames(element, &actions) == .success,
              let names = actions as? [String], names.contains(kAXPressAction) else { return false }
        return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    /// Whether the keyboard focus, in whichever app has it, is a password field (web pages' included).
    static func focusIsSecure() -> Bool {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.3)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
        let element = value as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.3)
        var subrole: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole) == .success else { return false }
        return (subrole as? String) == kAXSecureTextFieldSubrole
    }

    /// The process owning the frontmost visible window at a point (menus and the menu bar included), not Whisper.
    private static func appUnder(_ point: CGPoint) -> pid_t? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let me = getpid()
        for window in windows {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  rect.contains(point) else { continue }
            return pid
        }
        return nil
    }
}
