import Cocoa
import Combine
import SwiftUI

// MARK: - Where the pill sits

/// One of nine spots on the screen: top, middle or bottom × left, center or right. Chosen in Settings or
/// from the menu bar.
enum PillSpot: String, CaseIterable, Identifiable {
    case tl, tc, tr, ml, mc, mr, bl, bc, br

    var id: String { rawValue }
    var row: Character { rawValue.first! }      // t, m, b
    var column: Character { rawValue.last! }    // l, c, r

    /// On the left or right edge the pill stands upright. Everywhere else, corners included, it lies flat
    /// along the top or bottom edge.
    var vertical: Bool { row == "m" && column != "c" }

    var title: String {
        let col = column == "l" ? "Left" : column == "c" ? "Center" : "Right"
        let row = row == "t" ? "Top" : row == "m" ? "Middle" : "Bottom"
        return "\(col) · \(row)"
    }

    /// Which edge of its window the pill hugs, so it grows inward from the screen edge.
    var alignment: Alignment {
        switch (row, column) {
        case ("t", "l"): return .topLeading
        case ("t", "c"): return .top
        case ("t", _): return .topTrailing
        case ("m", "l"): return .leading
        case ("m", "c"): return .center
        case ("m", _): return .trailing
        case (_, "l"): return .bottomLeading
        case (_, "c"): return .bottom
        default: return .bottomTrailing
        }
    }

    static let margin: CGFloat = 10

    /// A frame of `size` at this spot inside the screen's usable area.
    func frame(size: NSSize, in area: NSRect) -> NSRect {
        let x: CGFloat
        switch column {
        case "l": x = area.minX + Self.margin
        case "c": x = area.midX - size.width / 2
        default: x = area.maxX - Self.margin - size.width
        }
        let y: CGFloat
        switch row {
        case "t": y = area.maxY - Self.margin - size.height
        case "m": y = area.midY - size.height / 2
        default: y = area.minY + Self.margin
        }
        return NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }

    /// Where a pill of `size` sits inside a window frame `canvas` placed at this spot.
    func place(_ size: NSSize, in canvas: NSRect) -> NSRect {
        let x = column == "l" ? canvas.minX : column == "c" ? canvas.midX - size.width / 2 : canvas.maxX - size.width
        let y = row == "t" ? canvas.maxY - size.height : row == "m" ? canvas.midY - size.height / 2 : canvas.minY
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }
}

// MARK: - Model

/// What the pill shows after a dictation, without words where a picture will do.
enum PillSignal: Equatable {
    case copied            // couldn't type into the app, so it's on the clipboard
    case cancelled         // Esc
    case noSpeech          // heard nothing
    case noMic             // microphone missing or not allowed
    case word(String)      // anything else, in a word or two
}

final class OverlayModel: ObservableObject {
    enum Phase: Equatable {
        case hidden, idle, listening, handsFree, processing
        case success(PillSignal)
        case error(PillSignal)
    }

    static let barCount = 20
    @Published var phase: Phase = .hidden
    @Published var levels: [CGFloat] = Array(repeating: 0, count: OverlayModel.barCount)
    @Published var hovered = false
    @Published var spot: PillSpot = .mr
    /// Upright on the left and right edges, flat elsewhere.
    @Published var vertical = true

    var onTalk: (() -> Void)?
    var onStop: (() -> Void)?

    func resetLevels() { levels = Array(repeating: 0, count: Self.barCount) }

    /// Newest level enters at the end; older ones scroll away.
    func push(_ level: Float) {
        var next = levels
        let previous = next.last ?? 0
        next.removeFirst()
        next.append(CGFloat(level) * 0.7 + previous * 0.3)
        levels = next
    }
}

/// Every size the pill takes. The window stays the same size; the pill animates inside it.
enum PillMetrics {
    static let thickness: CGFloat = 24
    static let circle: CGFloat = 26

    static func size(_ phase: OverlayModel.Phase, hovered: Bool, vertical: Bool) -> CGSize {
        func along(_ length: CGFloat, _ thickness: CGFloat) -> CGSize {
            vertical ? CGSize(width: thickness, height: length) : CGSize(width: length, height: thickness)
        }
        switch phase {
        case .hidden: return along(26, 5)
        case .idle: return hovered ? along(44, thickness) : along(26, 5)
        case .listening: return along(74, thickness)
        case .handsFree: return along(106, thickness)
        case .processing: return CGSize(width: circle, height: circle)
        case .success(let signal), .error(let signal):
            switch signal {
            case .noSpeech: return along(50, thickness)
            case .word(let text): return CGSize(width: wordWidth(text) + 22, height: thickness)
            case .copied, .cancelled, .noMic: return CGSize(width: circle, height: circle)
            }
        }
    }

    /// The window: big enough for every state, so nothing has to resize while the pill animates.
    static func canvas(vertical: Bool) -> NSSize {
        vertical ? NSSize(width: 180, height: 130) : NSSize(width: 240, height: 40)
    }

    static func wordWidth(_ text: String) -> CGFloat {
        let attributes: [NSAttributedString.Key: Any] = [.font: Hairline.nsFont(11, .heavy), .kern: 0.22]
        return ceil(NSAttributedString(string: text.uppercased(), attributes: attributes).size().width)
    }
}

// MARK: - Window

/// A borderless panel that floats above everything and never takes keyboard focus, so clicking it
/// leaves the cursor in the app the user was typing in. It lets clicks through except over the pill.
final class OverlayPanel: NSPanel {
    init(size: NSSize) {
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = true
        acceptsMouseMovedEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Takes the first click without activating Whisper.
final class PanelHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Controller

final class OverlayController {
    let model = OverlayModel()
    private let panel = OverlayPanel(size: PillMetrics.canvas(vertical: true))
    private let settings = AppSettings.shared
    private var restWork: DispatchWorkItem?
    private var collapseWork: DispatchWorkItem?
    private var orderOutWork: DispatchWorkItem?
    private var monitors: [Any] = []
    private var cancellables = Set<AnyCancellable>()
    private var screen: NSScreen?

    init() {
        panel.contentView = PanelHostingView(rootView: OverlayView(model: model))
        model.spot = PillSpot(rawValue: settings.pillSpot) ?? .mr
        model.vertical = model.spot.vertical
        screen = NSScreen.main

        settings.$showIdlePill
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] show in
                guard let self, self.model.phase == .idle || self.model.phase == .hidden else { return }
                self.applyRest(showIdle: show)
            }
            .store(in: &cancellables)
        settings.$pillSpot
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                guard let self else { return }
                self.model.spot = PillSpot(rawValue: value) ?? .mr
                self.place()
            }
            .store(in: &cancellables)
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.screen = NSScreen.main
            self?.place()
        }

        // Hover is worked out from the pointer position, so the window can let clicks through everywhere
        // except right over the pill.
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { [weak self] _ in self?.trackMouse() }) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in
            self?.trackMouse()
            return event
        }) {
            monitors.append(local)
        }

        place()
        rest()
    }

    // MARK: Phases (called by the dictation controller)

    func show(_ phase: OverlayModel.Phase) {
        restWork?.cancel()
        orderOutWork?.cancel()
        collapseWork?.cancel()
        collapseWork = nil
        // Dictation follows the screen you're working on.
        let mouse = NSEvent.mouseLocation
        if let current = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }), current != screen {
            screen = current
            place()
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
        model.hovered = false
        model.phase = phase
        trackMouse()
    }

    /// Shows a phase briefly, then returns to the resting state.
    func flash(_ phase: OverlayModel.Phase, duration: TimeInterval? = nil) {
        show(phase)
        var seconds = duration ?? 1.1
        if case .error(let signal) = phase {
            if case .word = signal { seconds = duration ?? 2.2 } else { seconds = duration ?? 1.5 }
            if settings.playSounds { Sound.error() }
        }
        let work = DispatchWorkItem { [weak self] in self?.rest() }
        restWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func rest() {
        restWork?.cancel()
        applyRest(showIdle: settings.showIdlePill)
    }

    private func applyRest(showIdle: Bool) {
        orderOutWork?.cancel()
        if showIdle {
            if !panel.isVisible { panel.orderFrontRegardless() }
            model.phase = .idle
        } else {
            model.hovered = false
            model.phase = .hidden
            // Let the pill fade out before the window goes.
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.model.phase == .hidden else { return }
                self.panel.orderOut(nil)
            }
            orderOutWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
        }
        trackMouse()
    }

    // MARK: Hover

    /// Where the pointer counts as being on the pill: a generous area around the small resting bar,
    /// the pill itself otherwise. Nil while the pill isn't interactive.
    private func hitRect() -> NSRect? {
        guard panel.isVisible, model.phase == .idle || model.phase == .handsFree else { return nil }
        let pill = model.spot.place(PillMetrics.size(model.phase, hovered: model.hovered, vertical: model.vertical),
                                    in: panel.frame)
        guard model.phase == .idle else { return pill }
        if model.hovered { return pill.insetBy(dx: -6, dy: -6) }
        return pill.insetBy(dx: model.vertical ? -10 : -8, dy: model.vertical ? -8 : -10)
    }

    private func trackMouse() {
        let inside = hitRect()?.contains(NSEvent.mouseLocation) ?? false
        if panel.ignoresMouseEvents == inside { panel.ignoresMouseEvents = !inside }
        guard model.phase == .idle else { return }
        if inside {
            collapseWork?.cancel()
            collapseWork = nil
            if !model.hovered { model.hovered = true }
        } else if model.hovered, collapseWork == nil {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.collapseWork = nil
                guard !(self.hitRect()?.contains(NSEvent.mouseLocation) ?? false) else { return }
                self.model.hovered = false
                self.trackMouse()
            }
            collapseWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
    }

    // MARK: Layout

    private func usableArea() -> NSRect {
        (screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func place() {
        if model.vertical != model.spot.vertical { model.vertical = model.spot.vertical }
        let frame = model.spot.frame(size: PillMetrics.canvas(vertical: model.vertical), in: usableArea())
        panel.setFrame(frame, display: true)
    }
}

// MARK: - SwiftUI

/// The fixed-size window content: the pill hugs the edge of its spot and animates inside.
struct OverlayView: View {
    @ObservedObject var model: OverlayModel

    var body: some View {
        let canvas = PillMetrics.canvas(vertical: model.vertical)
        ZStack(alignment: model.spot.alignment) {
            Color.clear
            PillBody(model: model)
        }
        .frame(width: canvas.width, height: canvas.height)
    }
}

/// The pill: one rounded shape that grows, shrinks and changes what's inside it, smoothly.
struct PillBody: View {
    @ObservedObject var model: OverlayModel
    private var v: Bool { model.vertical }

    private var failed: Bool {
        if case .error = model.phase { return true }
        return false
    }

    /// Ink on paper for a failure; paper on ink otherwise.
    private var foreground: Color { failed ? Hairline.ink : Hairline.paper }

    var body: some View {
        let size = PillMetrics.size(model.phase, hovered: model.hovered, vertical: v)
        let shape = Capsule(style: .continuous)
        ZStack {
            glyph
                .id(glyphKey)
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .scale(scale: 0.5)).animation(.easeOut(duration: 0.22).delay(0.08)),
                    removal: .opacity.animation(.easeIn(duration: 0.1))))
        }
        .frame(width: size.width, height: size.height)
        .background(shape.fill(failed ? Hairline.paper : Hairline.ink))
        .clipShape(shape)
        .overlay(shape.strokeBorder(Hairline.ink, lineWidth: failed ? 1 : 0))
        .opacity(model.phase == .hidden ? 0 : 1)
        .scaleEffect(model.phase == .hidden ? 0.4 : 1)
        .animation(.spring(response: 0.38, dampingFraction: 0.8), value: model.phase)
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: model.hovered)
    }

    private var glyphKey: String {
        switch model.phase {
        case .hidden: return "hidden"
        case .idle: return model.hovered ? "talk" : "rest"
        case .listening: return "listening"
        case .handsFree: return "handsFree"
        case .processing: return "working"
        case .success(let signal): return "success \(signal)"
        case .error(let signal): return "error \(signal)"
        }
    }

    @ViewBuilder private var glyph: some View {
        switch model.phase {
        case .hidden:
            Color.clear
        case .idle:
            if model.hovered {
                // The whole pill is the talk button.
                Button { model.onTalk?() } label: {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Hairline.paper)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Talk hands-free")
            } else {
                Color.clear.accessibilityLabel("Whisper")
            }
        case .listening:
            Waveform(levels: model.levels, vertical: v)
        case .handsFree:
            stack(spacing: 7) {
                BlinkDot()
                Waveform(levels: model.levels, vertical: v)
                StopButton { model.onStop?() }
            }
            .padding(v ? Edge.Set.top : .leading, 10)
            .padding(v ? Edge.Set.bottom : .trailing, 2)
        case .processing:
            Orbit()
                .accessibilityLabel("Writing")
        case .success(let signal), .error(let signal):
            switch signal {
            case .copied:
                symbol("clipboard.fill", label: "Copied to the clipboard")
            case .cancelled:
                symbol("xmark", label: "Cancelled")
            case .noMic:
                symbol("mic.slash.fill", label: "Microphone unavailable")
            case .noSpeech:
                Silence(vertical: v, color: foreground)
                    .accessibilityLabel("No speech heard")
            case .word(let text):
                Text(text).hairlineNav(.heavy).lineLimit(1).fixedSize().foregroundColor(foreground)
            }
        }
    }

    private func symbol(_ name: String, label: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 11, weight: .bold))
            .foregroundColor(foreground)
            .accessibilityLabel(label)
    }

    private func stack<Content: View>(spacing: CGFloat, @ViewBuilder _ content: () -> Content) -> some View {
        let layout = v ? AnyLayout(VStackLayout(spacing: spacing)) : AnyLayout(HStackLayout(spacing: spacing))
        return layout(content)
    }
}

/// Hands-free: a blinking dot says "still listening".
private struct BlinkDot: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.6)) { timeline in
            let on = Int(timeline.date.timeIntervalSinceReferenceDate / 0.6) % 2 == 0
            Circle()
                .fill(Hairline.paper)
                .frame(width: 6, height: 6)
                .opacity(on ? 1 : 0.2)
                .animation(.easeInOut(duration: 0.25), value: on)
        }
    }
}

/// A round stop button with a square in it.
private struct StopButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(hovering ? Hairline.stone : Hairline.paper)
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Hairline.ink)
                    .frame(width: 7, height: 7)
            }
            .frame(width: 20, height: 20)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("Stop")
    }
}

/// Writing: a little moon circling a softly pulsing dot.
private struct Orbit: View {
    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let angle = t.truncatingRemainder(dividingBy: 0.9) / 0.9 * 2 * .pi
            ZStack {
                Circle()
                    .stroke(Hairline.paper.opacity(0.25), lineWidth: 1)
                    .frame(width: 15, height: 15)
                Circle()
                    .fill(Hairline.paper)
                    .frame(width: 4, height: 4)
                    .offset(x: cos(angle) * 7.5, y: sin(angle) * 7.5)
                Circle()
                    .fill(Hairline.paper)
                    .frame(width: 4, height: 4)
                    .opacity(0.4 + 0.6 * (0.5 + 0.5 * cos(t * 2 * .pi / 1.2)))
            }
        }
    }
}

/// Heard nothing: a flat line of dots that shakes its head.
private struct Silence: View {
    let vertical: Bool
    let color: Color
    @State private var start = Date()

    var body: some View {
        TimelineView(.animation) { timeline in
            let elapsed = timeline.date.timeIntervalSince(start)
            let shake = elapsed < 1.2 ? sin(elapsed * 30) * 3.5 * exp(-elapsed * 3.2) : 0
            let layout = vertical ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 4))
            layout {
                ForEach(0..<5, id: \.self) { _ in
                    Circle().fill(color).frame(width: 3, height: 3)
                }
            }
            .offset(x: shake)
        }
    }
}

/// The newest 14 levels as rounded bars: standing up in a flat pill, lying down in an upright one.
private struct Waveform: View {
    let levels: [CGFloat]
    var vertical = false
    private static let shown = 14

    private static func length(_ level: CGFloat) -> CGFloat {
        2.5 + min(1, level * 1.05) * 11.5
    }

    var body: some View {
        let recent = Array(levels.suffix(Self.shown))
        Group {
            if vertical {
                VStack(spacing: 2) {
                    ForEach(recent.indices, id: \.self) { index in
                        Capsule().fill(Hairline.paper).frame(width: Self.length(recent[index]), height: 2)
                    }
                }
                .frame(width: 17)
            } else {
                HStack(spacing: 2) {
                    ForEach(recent.indices, id: \.self) { index in
                        Capsule().fill(Hairline.paper).frame(width: 2, height: Self.length(recent[index]))
                    }
                }
                .frame(height: 17)
            }
        }
        .animation(.linear(duration: 0.07), value: levels)
    }
}

// MARK: - Snapshots for checking the look without a screen (Whisper --render-overlay <folder>)
// WHISPER_SNAPSHOT_SCALE sets the pixel scale (default 2); WHISPER_SNAPSHOT_CLEAR=1 drops the backdrop;
// WHISPER_SNAPSHOT_DARK=1 draws the pill as it looks in dark mode.

enum OverlaySnapshots {
    @MainActor static func render(to folder: String) {
        let env = ProcessInfo.processInfo.environment
        let scale = CGFloat(Double(env["WHISPER_SNAPSHOT_SCALE"] ?? "") ?? 2)
        let backdrop = env["WHISPER_SNAPSHOT_CLEAR"] != nil ? Color.clear : Hairline.stone
        let appearance = NSAppearance(named: env["WHISPER_SNAPSHOT_DARK"] != nil ? .darkAqua : .aqua)!
        let model = OverlayModel()
        model.levels = (0..<OverlayModel.barCount).map { CGFloat(0.15 + 0.7 * abs(sin(Double($0) * 0.55))) }
        let phases: [(String, OverlayModel.Phase, Bool)] = [
            ("1-rest", .idle, false), ("2-hover", .idle, true), ("3-listening", .listening, false),
            ("4-handsfree", .handsFree, false), ("5-writing", .processing, false),
            ("6-copied", .success(.copied), false), ("7-cancelled", .error(.cancelled), false),
            ("8-no-speech", .error(.noSpeech), false), ("9-no-mic", .error(.noMic), false),
            ("10-word", .error(.word("Offline")), false),
        ]
        for vertical in [false, true] {
            model.vertical = vertical
            for (name, phase, hovered) in phases {
                model.phase = phase
                model.hovered = hovered
                let view = PillBody(model: model).padding(24).background(backdrop)
                    .environment(\.colorScheme, appearance.name == .darkAqua ? .dark : .light)
                appearance.performAsCurrentDrawingAppearance {
                    save(view, to: folder, name: (vertical ? "upright-" : "flat-") + name, scale: scale)
                }
            }
        }
        saveLogos(to: folder)
        for dark in [false, true] {
            let png = WhisperLogo.appIcon(pixels: 256, dark: dark).representation(using: .png, properties: [:])
            try? png?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(dark ? "12-icon-dark.png" : "12-icon-light.png"))
        }
    }

    @MainActor private static func save<V: View>(_ view: V, to folder: String, name: String, scale: CGFloat) {
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        guard let tiff = renderer.nsImage?.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }

    /// The menu-bar logo in each state, side by side on paper, at 4×.
    private static func saveLogos(to folder: String) {
        let images = [MenuBarLogo.Mode.idle, .recording, .processing, .needsSetup].map { MenuBarLogo.image($0) }
        let pad: CGFloat = 12, scale: CGFloat = 4
        let width = images.reduce(pad) { $0 + $1.size.width + pad }
        let height = (images.map(\.size.height).max() ?? 22) + pad * 2
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(srgbRed: 0.937, green: 0.933, blue: 0.925, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        var x = pad
        for image in images {
            image.draw(in: NSRect(x: x, y: pad, width: image.size.width, height: image.size.height))
            x += image.size.width + pad
        }
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: folder).appendingPathComponent("11-menubar-logo.png"))
    }
}
