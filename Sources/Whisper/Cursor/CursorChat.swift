import AppKit
import SwiftUI

/// What's typed in the chat box, and which edge of its window the box hangs from.
@MainActor
final class CursorChatState: ObservableObject {
    nonisolated static let ask = "Ask Cursor"
    @Published var text = ""
    @Published var placeholder = CursorChatState.ask
    /// Under the board the box hangs from its window's top; low on the screen it sits on the bottom.
    @Published var anchorTop = true
    /// Bumped to put the caret back in the field.
    @Published var focus = 0
}

/// Type to Cursor instead of talking: tap fn + Control. The box floats under the board (or low on the screen) and
/// takes your typing without taking focus from your app, so Cursor still sees what you were doing. It stays for
/// follow-ups. Return asks, Option-Return starts a new line, and Esc or × closes it, as does clicking elsewhere
/// while it's empty.
@MainActor
final class CursorChatBox: NSObject, NSWindowDelegate {
    /// The window, with room around the box for its shadow and for the box to grow to five lines.
    static let size = CGSize(width: 620, height: 176)

    let state = CursorChatState()
    var onSubmit: ((String) -> Void)?
    private var panel: CursorChatPanel?

    var isOpen: Bool { panel?.isVisible == true }
    var isFocused: Bool { panel?.isKeyWindow == true }

    func open(at frame: NSRect, anchorTop: Bool, placeholder: String = CursorChatState.ask) {
        let panel = self.panel ?? makePanel()
        state.anchorTop = anchorTop
        state.placeholder = placeholder
        panel.setFrame(frame, display: true)
        panel.makeKeyAndOrderFront(nil)
        state.focus += 1
    }

    func move(to frame: NSRect, anchorTop: Bool, animated: Bool) {
        guard let panel, panel.isVisible else { return }
        state.anchorTop = anchorTop
        guard animated else {
            panel.setFrame(frame, display: true)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = CursorBoard.changeTime
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrame(frame, display: true)
        }
    }

    func close() {
        panel?.orderOut(nil)
        state.text = ""
        state.placeholder = CursorChatState.ask
    }

    private func submit() {
        let text = state.text.trimmed
        guard !text.isEmpty else { return }
        state.text = ""
        onSubmit?(text)
    }

    private func makePanel() -> CursorChatPanel {
        let panel = CursorChatPanel(state: state, submit: { [weak self] in self?.submit() }, close: { [weak self] in self?.close() })
        panel.delegate = self
        self.panel = panel
        return panel
    }

    func windowDidResignKey(_ notification: Notification) {
        if state.text.trimmed.isEmpty { close() }
    }
}

/// A floating window that takes the keyboard without activating Whisper, so the app you were in stays frontmost.
final class CursorChatPanel: NSPanel {
    private var onClose: (() -> Void)?

    init(state: CursorChatState, submit: @escaping () -> Void, close: @escaping () -> Void) {
        let frame = NSRect(origin: .zero, size: CursorChatBox.size)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = false
        sharingType = CursorPanel.capturable ? .readOnly : .none
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = CursorFirstMouseHostingView(rootView: CursorChatField(state: state, submit: submit, close: close))
        host.frame = frame
        host.autoresizingMask = [.width, .height]
        contentView = host
        onClose = close
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Whisper is never the active app while you type here, so the Edit shortcuts are handled here, not by its menu.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags == .command || flags == [.command, .shift], let key = event.charactersIgnoringModifiers?.lowercased() else {
            return super.performKeyEquivalent(with: event)
        }
        // ⌘W closes the box; ⌘Q and the rest belong to the app in front (its menu bar is the one showing), not to
        // Whisper.
        if key == "w", flags == .command {
            onClose?()
            return true
        }
        let action: Selector?
        switch (key, flags.contains(.shift)) {
        case ("v", false): action = #selector(NSText.paste(_:))
        case ("c", false): action = #selector(NSText.copy(_:))
        case ("x", false): action = #selector(NSText.cut(_:))
        case ("a", false): action = #selector(NSText.selectAll(_:))
        case ("z", false): action = Selector(("undo:"))
        case ("z", true): action = Selector(("redo:"))
        default: action = nil
        }
        if let action, NSApp.sendAction(action, to: nil, from: self) { return true }
        // Only real shortcuts (⌘ with a letter, digit or mark); ⌘← and ⌘⌫ still edit the text.
        let shortcut = key.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || ",.;'/[]-=`\\".unicodeScalars.contains($0) }
        guard action == nil, shortcut, isKeyWindow else { return super.performKeyEquivalent(with: event) }
        onClose?()
        CursorKeys.handBack(from: self, event: event, relay: CursorBoardPanel.relaysKeys)
        return true
    }
}

/// The box itself: one line that grows to five, a send arrow and a close ×, in the caption's paper and rule.
struct CursorChatField: View {
    @ObservedObject var state: CursorChatState
    let submit: () -> Void
    let close: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if !state.anchorTop { Spacer(minLength: 0) }
            HStack(alignment: .bottom, spacing: 8) {
                TextField(state.placeholder, text: $state.text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(Hairline.font(15))
                    .foregroundStyle(Hairline.ink)
                    .lineLimit(1...5)
                    .focused($focused)
                    .onSubmit(submit)
                    .padding(.vertical, 5)
                    .accessibilityLabel(state.placeholder)
                Button(action: submit) {
                    let empty = state.text.trimmed.isEmpty
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(empty ? Hairline.inkMuted : Hairline.paper)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(empty ? Color.clear : Hairline.ink))
                        .overlay(Circle().strokeBorder(empty ? Hairline.stone : Color.clear, lineWidth: 1))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(state.text.trimmed.isEmpty)
                .help("Ask (Return)")
                .accessibilityLabel("Ask")
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Hairline.inkMuted)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close (Esc)")
                .accessibilityLabel("Close")
            }
            .padding(.leading, 16)
            .padding(.trailing, 8)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Hairline.paperRaised))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Hairline.ink.opacity(0.85), lineWidth: 1))
            .shadow(color: .black.opacity(0.10), radius: 12, y: 4)
            .padding(14)
            if state.anchorTop { Spacer(minLength: 0) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { DispatchQueue.main.async { focused = true } }
        .onChange(of: state.focus) { DispatchQueue.main.async { focused = true } }
    }
}

// MARK: - Self-check

extension CursorChatBox {
    /// `Whisper --cursor-chat-check`: opens the chat box low on the screen for about a second, types a question into
    /// it, presses Return through the event queue, and prints whether the box took the keyboard while your app stayed
    /// in front, and what it sent. Then it puts a three-step drawing up, clicks it, presses ← and a letter, and prints
    /// whether the board took the keyboard, stepped back, and gave the keyboard back. Calls no model and types nothing
    /// into other apps. Exits 0 on success.
    ///
    /// macOS lets a window from a process started in a shell take over the front, unlike one from Whisper started the
    /// usual way (by Launch Services, as a menu-bar app). So the check runs in a fresh instance started the usual way,
    /// and this one prints its report.
    static func selfCheck(arguments: [String]) {
        Keychain.disabled = true
        if let index = arguments.firstIndex(of: "--report"), index + 1 < arguments.count {
            run(report: arguments[index + 1])
            return
        }
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else {
            run(report: nil)
            return
        }
        let report = FileManager.default.temporaryDirectory.appendingPathComponent("cursor-chat-check-\(UUID().uuidString).txt")
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = false
        config.addsToRecentItems = false
        config.arguments = ["--cursor-chat-check", "--report", report.path]
        NSWorkspace.shared.openApplication(at: bundle, configuration: config) { instance, error in
            DispatchQueue.main.async {
                guard let instance else {
                    print("Couldn't start the check: \(error?.localizedDescription ?? "unknown error")")
                    exit(2)
                }
                let deadline = Date().addingTimeInterval(20)
                func wait() {
                    guard instance.isTerminated || Date() > deadline else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: wait)
                        return
                    }
                    let text = (try? String(contentsOf: report, encoding: .utf8)) ?? "No report: the check didn't finish.\n"
                    try? FileManager.default.removeItem(at: report)
                    print(text, terminator: "")
                    exit(text.contains("PASS") ? 0 : 1)
                }
                wait()
            }
        }
    }

    private static func run(report: String?) {
        var lines: [String] = []
        func say(_ line: String) {
            lines.append(line)
            print(line)
        }
        func finish(_ ok: Bool) -> Never {
            say(ok ? "PASS" : "FAIL")
            if let report { try? (lines.joined(separator: "\n") + "\n").write(toFile: report, atomically: true, encoding: .utf8) }
            exit(ok ? 0 : 1)
        }
        let overlay = CursorOverlayController()
        let display = CursorDisplay.underPointer()
        let before = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
        var sent: String?
        overlay.onAsk = { sent = $0 }
        overlay.openChat(on: display)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            let window = NSApp.windows.first { $0 is CursorChatPanel }
            let field = window?.firstResponder as? NSTextView
            let key = window?.isKeyWindow ?? false
            let after = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
            let locked = after == "loginwindow"
            say("Box has the keyboard: \(key). Frontmost app: \(after) (was \(before)). Caret in the field: \(field != nil).")
            if locked { say("The screen is locked, so no window can take the keyboard: unlock it and run this again.") }
            else if !key { say("Something else is holding the keyboard, probably a system dialog. Close it and run this again.") }
            field?.insertText("How does a heat pump work?", replacementRange: NSRange(location: NSNotFound, length: 0))
            if let window, let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                       context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                                       isARepeat: false, keyCode: 36) {
                NSApp.postEvent(enter, atStart: false)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                say("Return sent: \(sent.map { "\"\($0)\"" } ?? "nothing"). Box still open for a follow-up: \(overlay.isChatOpen).")
                overlay.closeChat()
                let chat = sent == "How does a heat pump work?" && after == before && (key || locked)
                checkBoard(overlay, before: before, say: say) { board in finish(chat && (board || locked)) }
            }
        }
    }

    private static func checkBoard(_ overlay: CursorOverlayController, before: String, say: @escaping (String) -> Void,
                                   done: @escaping (Bool) -> Void) {
        CursorBoardPanel.relaysKeys = false
        var stepped: [Int] = []
        overlay.onStep = { delta in
            stepped.append(delta)
            if delta < 0 { overlay.stepBack() }
        }
        for n in 1...3 {
            overlay.draw(CursorDrawSpec(json: ["title": "Check", "say": "Step \(n)",
                                               "shapes": [["type": "circle", "at": [250 * n, 330], "r": 50]]]))
        }
        func key(_ code: UInt16, _ text: String, to window: NSWindow) {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: code == 123 ? [.numericPad, .function] : [],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, characters: text, charactersIgnoringModifiers: text,
                                               isARepeat: false, keyCode: code) else { return }
            NSApp.postEvent(event, atStart: false)
        }
        func front() -> String { NSWorkspace.shared.frontmostApplication?.localizedName ?? "?" }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.3, overlay.drawingEnds.timeIntervalSinceNow + 0.3)) {
            guard let panel = NSApp.windows.first(where: { $0 is CursorBoardPanel }) as? CursorBoardPanel,
                  let surface = panel.contentView as? CursorDragSurface,
                  let click = NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 60, y: 60), modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                say("Board: its window didn't appear.")
                done(false)
                return
            }
            let canBack = overlay.chromeState.canBack
            surface.mouseDown(with: click)
            surface.mouseUp(with: click)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                let clicked = panel.isKeyWindow, first = front()
                say("Board: ‹ on: \(canBack). A click gives it the keyboard: \(clicked). Frontmost app: \(first) (was \(before)).")
                key(123, String(UnicodeScalar(UInt16(NSLeftArrowFunctionKey)).map(Character.init) ?? " "), to: panel)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    let showing = overlay.boardSteps.count, forward = overlay.chromeState.canForward
                    say("← steps back: \(stepped == [-1]), showing \(showing) of \(overlay.allSteps.count) steps, › on: \(forward).")
                    key(0, "a", to: panel)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        let kept = panel.isKeyWindow, last = front()
                        say("A letter gives the keyboard back: \(!kept). Whisper still active: \(NSApp.isActive). Frontmost app: \(last).")
                        overlay.closeBoard()
                        done(canBack && clicked && first == before && stepped == [-1] && showing == 2 && forward && !kept && last == before)
                    }
                }
            }
        }
    }
}
