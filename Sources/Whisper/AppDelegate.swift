import Cocoa
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private let demo: Bool
    private var statusItem: NSStatusItem!
    private var overlay: OverlayController!
    private var controller: DictationController!
    private let hotkeys = HotkeyMonitor()
    private var dashboardWindow: NSWindow?
    private var tapRetryTimer: Timer?
    private var appearanceObservation: NSKeyValueObservation?

    init(demo: Bool) {
        self.demo = demo
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The Dock icon follows light and dark mode (the icon file on disk is the light one).
        updateAppIcon()
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.updateAppIcon() }
        }
        installMainMenu()
        overlay = OverlayController()
        if demo { runDemo(); return }

        controller = DictationController(overlay: overlay)
        controller.onStateChange = { [weak self] state in self?.updateStatusIcon(state) }
        controller.onNeedsSettings = { [weak self] in self?.openDashboard(.general) }
        overlay.model.onTalk = { [weak self] in self?.controller.talkFromPill() }
        overlay.model.onStop = { [weak self] in self?.controller.stopFromPill() }
        setUpStatusItem()

        hotkeys.onFnDown = { [weak self] in self?.controller.fnDown() }
        hotkeys.onFnUp = { [weak self] in self?.controller.fnUp() }
        hotkeys.onSpaceWhileFnHeld = { [weak self] in self?.controller.spaceWhileFnHeld() ?? false }
        hotkeys.onOtherKeyWhileFnHeld = { [weak self] in self?.controller.otherKeyWhileFnHeld() }
        hotkeys.onEscape = { [weak self] in self?.controller.escapePressed() ?? false }
        startHotkeys()

        Log.info("Whisper started")
        let settings = AppSettings.shared
        if settings.speechEngine == .onDevice { SpeechModels.warmUp() }
        if settings.effectiveCleanupProvider == .onDevice { AppleIntelligence.warmUp() }
        _ = StatsStore.shared
        settings.importLegacyKeys { [weak self] in
            if !Permissions.accessibility || Permissions.microphone != .authorized {
                self?.openDashboard(.general)
            }
        }
    }

    // MARK: fn key listener

    private func startHotkeys() {
        if hotkeys.start() {
            Log.info("Listening for the fn key")
            return
        }
        Log.info("Waiting for Accessibility permission to listen for the fn key")
        Permissions.promptAccessibility()
        tapRetryTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            if self.hotkeys.start() {
                timer.invalidate()
                Log.info("Accessibility granted; listening for the fn key")
                self.updateStatusIcon(.idle)
            }
        }
    }

    private func updateAppIcon() {
        guard WhisperLogo.mask != nil else { return }
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        NSApp.applicationIconImage = WhisperLogo.appIconImage(dark: dark)
    }

    // MARK: Menu bar

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateStatusIcon(.idle)
    }

    /// The menu-bar item is Whisper's logo; it changes while listening and writing.
    private func updateStatusIcon(_ state: DictationController.State) {
        let mode: MenuBarLogo.Mode
        switch state {
        case .idle: mode = hotkeys.isRunning ? .idle : .needsSetup
        case .recording: mode = .recording
        case .processing: mode = .processing
        }
        statusItem?.button?.title = ""
        statusItem?.button?.image = MenuBarLogo.image(mode)
        statusItem?.button?.imagePosition = .imageOnly
        statusItem?.button?.imageScaling = .scaleNone
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status = hotkeys.isRunning ? "Hold fn to dictate" : "Needs Accessibility permission"
        menu.addItem(disabledItem(status))
        menu.addItem(disabledItem("Hands-free: double-tap fn, or fn + Space"))
        menu.addItem(.separator())

        let recent = NSMenuItem(title: "Recent", action: nil, keyEquivalent: "")
        let recentMenu = NSMenu()
        let entries = HistoryStore.shared.entries.suffix(10).reversed()
        if entries.isEmpty {
            recentMenu.addItem(disabledItem("No dictations yet"))
        } else {
            for entry in entries {
                let title = entry.text.replacingOccurrences(of: "\n", with: " ")
                let item = NSMenuItem(title: title.count > 60 ? String(title.prefix(57)) + "…" : title,
                                      action: #selector(copyEntry(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry.text
                item.toolTip = entry.text
                recentMenu.addItem(item)
            }
        }
        recent.submenu = recentMenu
        menu.addItem(recent)

        let showPill = NSMenuItem(title: AppSettings.shared.showIdlePill ? "Hide Pill" : "Show Pill",
                                  action: #selector(togglePill), keyEquivalent: "p")
        showPill.target = self
        menu.addItem(showPill)
        let position = NSMenuItem(title: "Pill Position", action: nil, keyEquivalent: "")
        let positionMenu = NSMenu()
        for spot in PillSpot.allCases {
            let item = NSMenuItem(title: spot.title, action: #selector(pickSpot(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = spot.rawValue
            item.state = AppSettings.shared.pillSpot == spot.rawValue ? .on : .off
            positionMenu.addItem(item)
        }
        position.submenu = positionMenu
        menu.addItem(position)
        menu.addItem(.separator())

        let pasteLast = NSMenuItem(title: "Paste Last Dictation", action: #selector(pasteLast), keyEquivalent: "")
        pasteLast.target = self
        pasteLast.isEnabled = !HistoryStore.shared.entries.isEmpty
        menu.addItem(pasteLast)
        menu.addItem(.separator())

        let dashboard = NSMenuItem(title: "Open Whisper…", action: #selector(openHome), keyEquivalent: "o")
        dashboard.target = self
        menu.addItem(dashboard)
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        let log = NSMenuItem(title: "Open Log", action: #selector(openLog), keyEquivalent: "")
        log.target = self
        menu.addItem(log)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Whisper", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func copyEntry(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func pasteLast() {
        guard let text = HistoryStore.shared.entries.last?.text else { return }
        // Give the menu time to close so focus is back in the previous app.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            let settings = AppSettings.shared
            Paster.insert(text, autoPaste: true, restoreClipboard: settings.restoreClipboard)
        }
    }

    @objc private func togglePill() {
        AppSettings.shared.showIdlePill.toggle()
    }

    @objc private func pickSpot(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        AppSettings.shared.pillSpot = raw
        AppSettings.shared.showIdlePill = true
    }

    @objc private func openLog() {
        NSWorkspace.shared.open(Log.fileURL)
    }

    @objc func openHome() { openDashboard(.home) }
    @objc func openSettings() { openDashboard(.models) }

    func openDashboard(_ page: DashboardPage) {
        DashboardRouter.shared.page = page
        if dashboardWindow == nil {
            let window = DashboardWindow.make()
            window.delegate = self
            window.setFrameAutosaveName("WhisperDashboard")
            if !window.setFrameUsingName("WhisperDashboard") { window.center() }
            dashboardWindow = window
        }
        // Show in the Dock and ⌘-Tab while the window is open.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        dashboardWindow?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === dashboardWindow else { return }
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { openDashboard(.home) }
        return true
    }

    /// Menu-bar apps have no visible main menu, but ⌘C/⌘V/⌘A in text fields still need one.
    private func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Whisper", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.mainMenu = main
    }

    // MARK: Demo (Whisper --demo): plays every overlay state once, for checking the look.

    private func runDemo() {
        overlay.show(.listening)
        var t = 0.0
        let levels = Timer.scheduledTimer(withTimeInterval: 1.0 / 45, repeats: true) { [weak self] _ in
            t += 1.0 / 45
            let value = 0.3 + 0.35 * sin(t * 7) * sin(t * 2.3) + Double.random(in: 0...0.3)
            self?.overlay.model.push(Float(max(0, min(1, value))))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { self.overlay.show(.handsFree) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { levels.invalidate(); self.overlay.show(.processing) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 7.0) { self.overlay.flash(.success(.copied)) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.5) { self.overlay.flash(.error(.noSpeech)) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12.0) { NSApp.terminate(nil) }
    }
}
