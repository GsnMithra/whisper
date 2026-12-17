import AppKit
import Combine
import SwiftUI

// MARK: - Model

/// What Cursor's label says: a picture while it listens, thinks or talks, a word or two while it works.
enum CursorStatus: Equatable {
    case listening
    case thinking
    case speaking
    case acting(String)     // clicking, typing… with a label like "EXPORT"
    case pointing(String)   // showing where something is
    case waiting(String)    // pointing, waiting for the user to click there
    case note(String)       // a short message, e.g. "Didn't catch that"
}

struct CursorRipple: Identifiable {
    let id = UUID()
    let point: CGPoint
    let count: Int
    let begin: Date
}

/// The cursor's flight from one spot to another along a gentle arc.
struct CursorGlide: Equatable {
    let from: CGPoint
    let to: CGPoint
    let control: CGPoint
    let start: Date
    let duration: TimeInterval

    init(from: CGPoint, to: CGPoint, start: Date = Date()) {
        self.from = from
        self.to = to
        self.start = start
        let dx = to.x - from.x, dy = to.y - from.y
        let distance = max(1, hypot(dx, dy))
        duration = min(0.62, max(0.24, 0.2 + Double(distance) / 2800))
        // Bend the path a little, always upward like a thrown ball, so it reads as flying rather than sliding.
        var nx = -dy / distance, ny = dx / distance
        if ny > 0 { nx = -nx; ny = -ny }
        let bend = min(distance * 0.14, 90)
        control = CGPoint(x: (from.x + to.x) / 2 + nx * bend, y: (from.y + to.y) / 2 + ny * bend)
    }

    func position(at date: Date) -> CGPoint {
        let t = CursorEase.inOut(CursorEase.progress(date, start, duration))
        let u = 1 - t
        return CGPoint(x: u * u * from.x + 2 * u * t * control.x + t * t * to.x,
                       y: u * u * from.y + 2 * u * t * control.y + t * t * to.y)
    }

    func finished(at date: Date) -> Bool { date.timeIntervalSince(start) >= duration }
}

final class CursorOverlayModel: ObservableObject {
    @Published var shown = false
    @Published var position: CGPoint = .zero
    @Published var glide: CursorGlide?
    @Published var status: CursorStatus = .thinking
    @Published var caption: String?
    @Published var levels: [CGFloat] = Array(repeating: 0, count: CursorOverlayModel.barCount)
    @Published var ripples: [CursorRipple] = []
    @Published var target: CGPoint?
    @Published var pop: (point: CGPoint, at: Date)?
    @Published var canvas: CGSize = CGSize(width: 1440, height: 900)
    @Published var board: CursorBoard?
    @Published var inks: [CursorInk] = []
    @Published var moves: [CursorMove] = []
    @Published var pen: [CursorPenSegment] = []
    @Published var animating = false
    /// Graphs and named shapes drawn so far, so later steps can plot on them and join them with arrows. The board
    /// and the screen each keep their own, since their coordinates differ.
    var boardRegistry = CursorRegistry()
    var screenRegistry = CursorRegistry()
    /// Snapshots only: render this instant instead of now.
    var frozen: Date?

    static let barCount = 9

    var hasDrawings: Bool { board != nil || !inks.isEmpty }
    /// The board, if it's up and not on its way out.
    var openBoard: CursorBoard? { board?.fadeAt == nil ? board : nil }

    func push(_ level: Float) {
        var next = levels
        let previous = next.last ?? 0
        next.removeFirst()
        next.append(CGFloat(level) * 0.7 + previous * 0.3)
        levels = next
    }

    /// Where the cursor is: riding the pen while drawing, mid-flight while gliding, else resting.
    func currentPosition(at date: Date) -> CGPoint {
        if let pen = CursorPenSegment.position(pen, at: date) {
            guard pen.onBoard, let board else { return pen.point }
            return board.frame(at: date).place(pen.point)
        }
        guard let glide else { return position }
        return glide.finished(at: date) ? glide.to : glide.position(at: date)
    }
}

/// Graphs and named shapes, by id.
struct CursorRegistry {
    var axes: [String: CursorAxes] = [:]
    var lastAxes: String?
    var targets: [String: CursorTarget] = [:]
}

// MARK: - Window

/// A clear, click-through panel covering one display, above everything (menus included). It never takes
/// focus and is left out of screenshots and screen sharing.
final class CursorPanel: NSPanel {
    /// `--cursor-preview` only: let screen recordings see Cursor, to check its animation. Normally it's hidden from them.
    nonisolated(unsafe) static var capturable = false

    init(frame: NSRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .screenSaver
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        sharingType = Self.capturable ? .readOnly : .none
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Controller

/// Shows Cursor: it pops out of the screen when called, flies to what it's talking about, clicks with a ripple,
/// draws with its own cursor as the pen, and dissolves when it's done. Nothing of it stays on screen between
/// requests except a drawing you're still reading, which fades as soon as you click or type.
@MainActor
final class CursorOverlayController {
    let model = CursorOverlayModel()
    private var panel: CursorPanel?
    private(set) var display: CursorDisplay?
    private var hideWork: DispatchWorkItem?
    private var animateWork: DispatchWorkItem?
    private var animatingUntil = Date.distantPast
    private(set) var drawingEnds = Date.distantPast
    /// The steps drawn on the board as the model wrote them, to replay or save it.
    private(set) var boardSteps: [[String: Any]] = []
    private var chrome: CursorBoardPanel?
    private var dragStart: CGSize?
    let chromeState = CursorChromeState()
    /// The board's buttons. Without these, close just takes the drawing away and replay does nothing.
    var onClose: (() -> Void)?
    var onReplay: (() -> Void)?
    private var chatBox: CursorChatBox?
    /// A question typed into the chat box.
    var onAsk: ((String) -> Void)?
    /// The board's ‹ › and ? buttons (and ← → once the board has been clicked).
    var onStep: ((Int) -> Void)?
    var onQuiz: (() -> Void)?
    /// While you step back through a lesson: all of it, so › can bring the rest back.
    private var lessonSteps: [[String: Any]]?
    /// Set while steps are redrawn at once (stepping back): the past instant their drawing is timed from.
    private var instantClock: Date?
    /// Snapshots and video export: drawn without any window.
    private var offscreen = false
    /// Video export: the board never moves aside (only the board is filmed).
    private var staysPut = false
    /// Where the board was before it moved aside for something Cursor marked or pointed at on the screen. It goes
    /// back once that's gone, unless you've moved it yourself since.
    private var dodgeHome: (shift: CGSize, scale: CGFloat)?
    /// Where the board was at full size before its button made it small, and where it went: it goes back there
    /// when made full size again, unless it's been moved since.
    private var tucked: (full: CGSize, small: CGSize)?
    /// Every step drawn, as the model wrote it, while a test run records them (`--cursor-ask` with WHISPER_ASK_RECORD).
    var recorded: [[String: Any]]?
    /// Counts plays of the board's timeline, so an old play's end doesn't stop a newer one.
    private var playToken = 0
    /// Where Cursor last pointed on the screen (without drawing a mark), in overlay points, while it matters.
    private var pointedSpot: CGRect?
    /// When the current question began: marks from earlier questions make way for this one's.
    private var turnBegan = Date.distantPast

    var isShown: Bool { model.shown }
    var isChatOpen: Bool { chatBox?.isOpen == true }
    /// The chat box has the keyboard: Esc closes it before anything else.
    var isChatFocused: Bool { chatBox?.isFocused == true }
    var hasDrawings: Bool { model.hasDrawings }
    var hasBoard: Bool { model.openBoard != nil }
    /// Marks drawn straight over the screen (not on the board) that are still showing.
    var hasMarkup: Bool { model.inks.contains { !$0.onBoard && $0.fadeAt == nil && !$0.placeholder } }

    /// Room kept under the board for the caption and the chat field.
    static let belowBoard: CGFloat = 150

    /// Pops Cursor out next to `point` (a global Quartz point, usually the user's pointer) without covering it.
    func summon(on display: CursorDisplay, near point: CGPoint, status: CursorStatus) {
        hideWork?.cancel()
        hideWork = nil
        let moved = self.display?.id != display.id
        if moved, model.hasDrawings { removeDrawings() }
        self.display = display
        place(on: display)
        if !model.shown || moved {
            let local = display.local(point)
            let spot = CGPoint(x: min(max(local.x + 26, 16), display.bounds.width - 60),
                               y: min(max(local.y + 22, 16), display.bounds.height - 40))
            model.glide = nil
            model.pen = []
            model.position = spot
            model.target = nil
            model.caption = nil
            model.status = status
            model.pop = (spot, Date())
            keepAnimating(until: Date().addingTimeInterval(0.6))
            withAnimation(.spring(response: 0.38, dampingFraction: 0.64)) { model.shown = true }
        } else {
            set(status)
        }
        panel?.orderFrontRegardless()
    }

    /// Snapshots only: draw for `display` without a window.
    func prepareOffscreen(_ display: CursorDisplay, staysPut: Bool = false) {
        offscreen = true
        self.staysPut = staysPut
        self.display = display
        model.canvas = display.bounds.size
    }

    func set(_ status: CursorStatus) {
        guard model.status != status else { return }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) { model.status = status }
    }

    func caption(_ text: String?) {
        guard model.caption != text else { return }
        model.caption = text
    }

    /// Flies to `point` (global Quartz) and returns once it has landed.
    func fly(to point: CGPoint) async {
        guard let display else { return }
        let destination = display.local(point)
        let now = Date()
        if model.openBoard != nil {
            let spot = CGRect(x: destination.x - 60, y: destination.y - 36, width: 120, height: 72)
            pointedSpot = spot
            dodge(markedSpots + [spot], at: now)
        }
        let from = model.currentPosition(at: now)
        model.pen = []
        guard hypot(destination.x - from.x, destination.y - from.y) > 2 else {
            model.glide = nil
            model.position = destination
            return
        }
        let glide = CursorGlide(from: from, to: destination, start: now)
        model.position = destination
        model.glide = glide
        keepAnimating(until: now.addingTimeInterval(glide.duration + 0.05))
        try? await Task.sleep(nanoseconds: UInt64(glide.duration * 1_000_000_000))
        if model.glide == glide { model.glide = nil }
    }

    func ripple(at point: CGPoint, count: Int = 1) {
        guard let display else { return }
        let ripple = CursorRipple(point: display.local(point), count: max(1, count), begin: Date())
        model.ripples.append(ripple)
        keepAnimating(until: Date().addingTimeInterval(0.5 + Double(count) * 0.12))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.model.ripples.removeAll { $0.id == ripple.id }
        }
    }

    /// A pulsing ring where the user should click (global Quartz), or nil to remove it.
    func target(_ point: CGPoint?) {
        guard let display else { return }
        model.target = point.map { display.local($0) }
    }

    // MARK: Drawing

    /// Draws one step and returns how long it takes. The cursor becomes the pen for the duration.
    @discardableResult
    func draw(_ spec: CursorDrawSpec) -> TimeInterval {
        recorded?.append(spec.json)
        guard let display else { return 0 }
        let now = Date()
        let base = instantClock ?? max(now, drawingEnds)
        var t: TimeInterval = 0
        func at(_ offset: TimeInterval) -> Date { base.addingTimeInterval(offset) }
        var pen = model.currentPosition(at: base)
        model.glide = nil

        let boardOpen = model.board != nil && model.board?.fadeAt == nil
        // A step goes on the board unless it says otherwise; one with nothing to draw doesn't open a board.
        let onBoard = spec.board ?? (boardOpen || !spec.shapes.isEmpty || spec.title != nil)
        if spec.clear, model.hasDrawings {
            fadeDrawings(at: base, keepBoard: onBoard)
            t += 0.2
        }
        if spec.clear {
            model.boardRegistry = CursorRegistry()
            model.screenRegistry = CursorRegistry()
            // Redrawn at once, the new drawing is timed before the old one's moves: they'd turn it too.
            if instantClock != nil { model.moves = [] }
        }
        if onBoard {
            if !boardOpen {
                model.board = CursorBoard(rect: boardRect(for: display), title: spec.title, begin: at(t))
                model.boardRegistry = CursorRegistry()
                dodgeHome = nil
                tucked = nil
                chromeState.scale = 1
                boardSteps = []
                startTimeline(knobs: spec.knobs)
                showChrome(at: at(t))
                t += 0.24
            } else if spec.clear {
                // A new drawing on the same board: back to its first size.
                model.board?.title = spec.title
                if var board = model.board, board.size != CursorBoard.standard {
                    board.change(size: CursorBoard.standard, shift: fittedShift(board, size: CursorBoard.standard), at: at(0))
                    model.board = board
                    moveChrome(at: at(0))
                }
                boardSteps = []
                startTimeline(knobs: spec.knobs)
            } else if let title = spec.title {
                model.board?.title = title
            }
            boardSteps.append(spec.json)
            chromeState.saved = nil
            updateStepButtons()
            if !spec.knobs.isEmpty {
                CursorKnobs.declare(spec.knobs)
                chromeState.knobs = Array(CursorKnobs.all.suffix(CursorKnobs.most))
            }
        }
        if !spec.erase.isEmpty {
            var erased = false
            for index in model.inks.indices where model.inks[index].fadeAt == nil {
                if let tag = model.inks[index].tag, spec.erase.contains(tag) {
                    model.inks[index].fadeAt = at(t)
                    erased = true
                }
            }
            if erased {
                t += 0.22
                scheduleSweep(after: at(t + 0.1))
            }
        }

        var builder = makeBuilder(onBoard: onBoard && model.board != nil, display: display)
        for shape in spec.shapes where CursorInkBuilder.nodeTypes.contains(shape.type) { builder.register(shape) }
        var segments: [CursorPenSegment] = []
        var groups: [[CursorInk]] = []
        var lives: [(live: CursorLive, spec: CursorShapeSpec)] = []
        let sweep = spec.sweep ?? CursorSweepSpec()
        for shape in spec.shapes {
            builder.register(shape)
            var inks = builder.build(shape)
            if shape.dynamic, !CursorInkBuilder.axesTypes.contains(shape.type) {
                // It moves while t sweeps: rebuilt every frame from its spec, with the graphs known now. Its label
                // keeps one side while it moves, rather than hopping round what it passes.
                var still = builder
                still.occupied = CursorOccupancy(area: builder.occupied.area)
                let frozen = still, json = shape.json
                let series = shape.indexed || CursorInkBuilder.planeTypes.contains(shape.type)
                let live = CursorLive(from: sweep.from, to: sweep.to) { t in
                    // A series that moves (its count grows with t, or a knob moves its steps) is one ink.
                    CursorShapeSpec(json: json, t: t).flatMap { series ? CursorInk.merged(frozen.build($0)) : frozen.build($0).first }
                }
                if series, let whole = CursorInk.merged(inks) { inks = [whole] }
                if inks.isEmpty { // nothing to draw yet (a curve whose domain starts empty, say)
                    var placeholder = CursorInk()
                    placeholder.tag = shape.id
                    placeholder.onBoard = onBoard
                    placeholder.placeholder = true
                    inks = [placeholder]
                }
                inks = Array(inks.prefix(1))
                inks[0].live = live
                lives.append((live, shape))
            }
            builder.note(inks)
            builder.remember(shape, inks)
            groups.append(inks)
        }
        let registry = CursorRegistry(axes: builder.axes, lastAxes: builder.lastAxes, targets: builder.targets)
        if onBoard { model.boardRegistry = registry } else { model.screenRegistry = registry }
        if !onBoard {
            let fresh = groups.joined().filter { !$0.placeholder }
            if !fresh.isEmpty {
                makeWay(for: Array(fresh), at: at(t))
                // You can't see what's marked through the board: it moves aside (or shrinks out of the way) first.
                dodge(markedSpots + fresh.map { Self.extent(of: $0) }, at: at(0))
            }
        }
        // Make room first if this step reaches past the board's edge.
        if onBoard {
            // Something to play or turn: the timeline and knobs get a strip of their own along the bottom.
            let bar = lives.contains { $0.spec.clocked } || chromeState.animated || !chromeState.knobs.isEmpty
            growBoard(toFit: Array(groups.joined()), at: at(0), animated: boardOpen, bar: bar)
        }
        // Board drawings are built where the board first sat, at full size, and drawn wherever it is now.
        let drawnOn = onBoard ? model.board : nil
        if let drawnOn { pen = drawnOn.logical(pen) }

        // The pen traces each shape in turn; copies (repeat, mirror) and the rest of a bar chart appear beside
        // their original a beat behind. A busy step is drawn faster, so no step drags.
        let gap: TimeInterval = 0.03
        func travelTime(_ distance: CGFloat) -> TimeInterval { min(0.26, max(0.07, Double(distance) / 2600)) }
        var natural: TimeInterval = 0
        var traced = 0
        var probe = pen
        for inks in groups {
            for ink in inks where ink.echo == 0 && !ink.placeholder {
                let distance = hypot(ink.start.x - probe.x, ink.start.y - probe.y)
                if distance > 2 { natural += travelTime(distance) }
                natural += ink.traceTime + gap
                probe = ink.end
                traced += 1
            }
        }
        let budget = min(6.5, 2.6 + 0.07 * Double(traced))
        let squeeze = natural > budget ? max(0.25, budget / natural) : 1
        var latest = at(t)
        var flowing = Date.distantPast
        for inks in groups {
            let originals = inks.filter { $0.echo == 0 }.count
            // However many copies, they arrive within the same window: a few a beat apart, a cloud as a quick cascade.
            let copies = Double(max(1, originals > 0 ? (inks.count - originals) / originals : 0))
            let seriesBeat = min(0.2, 2.4 / copies), copyBeat = min(0.05, 0.7 / copies)
            var begins: [Date] = [], durations: [TimeInterval] = []
            for (index, var ink) in inks.enumerated() {
                if ink.echo > 0, originals > 0, index >= originals, (index - originals) % originals < begins.count {
                    let source = (index - originals) % originals
                    // A series comes a step at a time; other copies a beat apart.
                    let delay = ink.series ? min(2.4, seriesBeat * Double(ink.echo)) : min(0.7, copyBeat * Double(ink.echo))
                    ink.begin = begins[source].addingTimeInterval(delay * max(0.5, squeeze))
                    ink.duration = durations[source]
                } else {
                    ink.begin = at(t)
                    ink.duration = ink.traceTime * squeeze
                    if !ink.placeholder {
                        let distance = hypot(ink.start.x - pen.x, ink.start.y - pen.y)
                        if distance > 2 {
                            let travel = travelTime(distance) * squeeze
                            segments.append(CursorPenSegment(begin: at(t), end: at(t + travel), kind: .travel(pen, ink.start),
                                                           onBoard: onBoard))
                            t += travel
                            ink.begin = at(t)
                        }
                        let kind: CursorPenSegment.Kind = ink.text != nil ? .write(ink.start, ink.end)
                            : ink.pops ? .write(ink.start, ink.start) : .trace(ink.path)
                        segments.append(CursorPenSegment(begin: at(t), end: at(t + ink.duration), kind: kind, onBoard: onBoard))
                        t += ink.duration + gap * squeeze
                        pen = ink.end
                    }
                    begins.append(ink.begin)
                    durations.append(ink.duration)
                }
                latest = max(latest, ink.begin.addingTimeInterval(ink.duration))
                if let ends = ink.flowEnds { flowing = max(flowing, ends) }
                model.inks.append(ink)
            }
        }

        if !lives.isEmpty, spec.sweep == nil, !lives.contains(where: { $0.spec.clocked }) {
            // Only knobs move them: drawn now, with nothing to sweep.
            for entry in lives {
                entry.live.begin = at(t)
                entry.live.duration = 0
            }
        } else if !lives.isEmpty {
            // The sweep: t runs, everything that depends on it moves, and the pen rides the lead shape.
            let lead = lives.last(where: { $0.spec.pen })
                ?? lives.last(where: { $0.spec.text == nil && !CursorInkBuilder.textTypes.contains($0.spec.type) })
                ?? lives[lives.count - 1]
            let leadStart = lead.live.rebuild(sweep.from)?.end ?? pen
            let distance = hypot(leadStart.x - pen.x, leadStart.y - pen.y)
            if distance > 2 {
                let travel = min(0.26, max(0.08, Double(distance) / 2600))
                segments.append(CursorPenSegment(begin: at(t), end: at(t + travel), kind: .travel(pen, leadStart), onBoard: onBoard))
                t += travel
            }
            t += 0.12
            for entry in lives {
                entry.live.begin = at(t)
                entry.live.duration = sweep.duration
            }
            // The board's timeline follows it, to play it again or drag through it afterwards.
            if onBoard, lives.contains(where: { $0.spec.clocked }) {
                chromeState.animated = true
                chromeState.held = nil
                chromeState.clock = CursorClock(begin: at(t), duration: sweep.duration, eased: true)
                playing(until: at(t + sweep.duration))
            }
            segments.append(CursorPenSegment(begin: at(t), end: at(t + sweep.duration), kind: .follow(lead.live, leadStart),
                                           onBoard: onBoard))
            t += sweep.duration
            pen = lead.live.rebuild(sweep.to)?.end ?? leadStart
        }

        if !spec.moves.isEmpty {
            let begin = at(t)
            var longest: TimeInterval = 0
            for move in spec.moves {
                let group = model.inks.filter { $0.tag == move.id && $0.fadeAt == nil && $0.onBoard == onBoard }
                guard !group.isEmpty else { continue }
                let around: CGPoint
                if let point = move.around {
                    around = builder.map(point)
                } else {
                    var box = CGRect.null
                    for ink in group {
                        box = box.union(ink.bounds.applying(CursorRenderer.transform(for: ink, moves: model.moves, at: .distantFuture)))
                    }
                    around = CGPoint(x: box.midX, y: box.midY)
                }
                model.moves.append(CursorMove(tag: move.id, begin: begin, duration: move.duration,
                                            by: CGPoint(x: move.by.x * builder.unit, y: move.by.y * builder.unit),
                                            rotate: -move.rotate * .pi / 180, around: around, scale: move.scale))
                longest = max(longest, move.duration)
            }
            t += longest
        }

        model.pen = model.pen.filter { $0.end > now } + segments
        model.position = drawnOn.map { $0.place(pen) } ?? pen
        let end = max(at(t), latest)
        drawingEnds = end
        if instantClock != nil { instantClock = end }
        keepAnimating(until: max(end.addingTimeInterval(0.1), flowing))
        return end.timeIntervalSince(now)
    }

    /// Fades every drawing away (and the board), then takes the window away if Cursor is gone too.
    func clearDrawings() {
        guard model.hasDrawings else { return }
        fadeDrawings(at: Date(), keepBoard: false)
    }

    /// Takes the drawing away: the board, everything on it, and any marks on the screen. Whatever was still to be
    /// drawn is dropped.
    func closeBoard() {
        let now = Date()
        model.pen = model.pen.filter { $0.end <= now }
        drawingEnds = min(drawingEnds, now)
        boardSteps = []
        lessonSteps = nil
        clearDrawings()
    }

    /// Fades only the marks drawn over the screen; the board stays (and comes back if it moved aside for them).
    func clearMarkup() {
        let now = Date()
        pointedSpot = nil
        var faded = false
        for index in model.inks.indices where !model.inks[index].onBoard && model.inks[index].fadeAt == nil {
            model.inks[index].fadeAt = now
            faded = true
        }
        guard faded else {
            comeBack(at: now)
            return
        }
        keepAnimating(until: now.addingTimeInterval(0.32))
        scheduleSweep(after: now.addingTimeInterval(0.34))
    }

    /// A new question: what Cursor pointed at for the last one no longer needs the board out of the way.
    func beginTurn() {
        turnBegan = Date()
        pointedSpot = nil
        comeBack(at: turnBegan)
    }

    private func fadeDrawings(at date: Date, keepBoard: Bool) {
        for index in model.inks.indices where model.inks[index].fadeAt == nil { model.inks[index].fadeAt = date }
        if !keepBoard, model.board != nil, model.board?.fadeAt == nil {
            model.board?.fadeAt = date
            hideChrome()
        }
        keepAnimating(until: date.addingTimeInterval(0.32))
        scheduleSweep(after: date.addingTimeInterval(0.34))
    }

    private func removeDrawings() {
        dodgeHome = nil
        pointedSpot = nil
        model.inks = []
        model.board = nil
        model.moves = []
        model.pen = []
        model.boardRegistry = CursorRegistry()
        model.screenRegistry = CursorRegistry()
        boardSteps = []
        lessonSteps = nil
        hideChrome()
        drawingEnds = .distantPast
    }

    private func scheduleSweep(after date: Date) {
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, date.timeIntervalSinceNow)) { [weak self] in
            self?.sweep()
        }
    }

    /// Forgets drawings that have finished fading.
    func sweep() {
        let now = Date()
        model.inks.removeAll { ink in ink.fadeAt.map { now.timeIntervalSince($0) >= 0.26 } ?? false }
        if let fade = model.board?.fadeAt, now.timeIntervalSince(fade) >= 0.28 {
            model.board = nil
            model.boardRegistry = CursorRegistry()
        }
        let tags = Set(model.inks.compactMap(\.tag))
        model.moves.removeAll { !tags.contains($0.tag) }
        comeBack(at: now)
        orderOutIfIdle()
    }

    private func makeBuilder(onBoard: Bool, display: CursorDisplay) -> CursorInkBuilder {
        var builder: CursorInkBuilder
        if onBoard, let board = model.board {
            let origin = board.origin, unit = board.unit
            builder = CursorInkBuilder(map: { CGPoint(x: origin.x + $0.x * unit, y: origin.y + $0.y * unit) },
                                     unit: unit, onBoard: true, maxTextWidth: board.logicalRect.width - 40)
        } else {
            builder = CursorInkBuilder(map: { display.local(display.point(Double($0.x), Double($0.y))) },
                                     unit: display.points(1), onBoard: false, maxTextWidth: 520)
        }
        let registry = onBoard ? model.boardRegistry : model.screenRegistry
        builder.axes = registry.axes
        builder.lastAxes = registry.lastAxes
        builder.targets = registry.targets
        // Labels keep clear of what's there already, and on the board below its title.
        if onBoard, let board = model.board {
            let rect = board.logicalRect
            builder.occupied = CursorOccupancy(area: CGRect(x: rect.minX + 6, y: rect.minY + 44, width: rect.width - 12, height: rect.height - 50))
        } else {
            builder.occupied = CursorOccupancy(area: CGRect(origin: .zero, size: model.canvas).insetBy(dx: 8, dy: 8))
        }
        for ink in model.inks where ink.onBoard == onBoard { builder.occupied.add(ink) }
        return builder
    }

    /// The board: a paper card in the middle of the screen, 1000 by 625 units.
    private func boardRect(for display: CursorDisplay) -> CGRect {
        let size = display.bounds.size
        let width = min(size.width * 0.62, 1000, (size.height - 210) / 0.625)
        let height = width * 0.625
        return CGRect(x: (size.width - width) / 2, y: max(24, (size.height - height) / 2 - 24), width: width, height: height)
    }

    /// Grows the board (right and down) to take in everything drawn on it, as far as the screen allows.
    private func growBoard(toFit inks: [CursorInk], at date: Date, animated: Bool, bar: Bool = false) {
        guard var board = model.board else { return }
        let reserve = bar ? (CursorTimelineBar.height + 18) / board.unit : 0
        var need = CGRect.null
        for ink in model.inks where ink.onBoard && ink.fadeAt == nil && !ink.placeholder { need = need.union(Self.extent(of: ink)) }
        for ink in inks where !ink.placeholder { need = need.union(Self.extent(of: ink)) }
        guard !need.isNull else { return }
        let cap = largestBoard(board)
        let size = CGSize(width: min(cap.width, max(board.size.width, (need.maxX - board.origin.x) / board.unit + 28)),
                          height: min(cap.height, max(board.size.height, (need.maxY - board.origin.y) / board.unit + 24 + reserve)))
        guard size.width > board.size.width + 0.5 || size.height > board.size.height + 0.5 else { return }
        let shift = fittedShift(board, size: size)
        if animated {
            board.change(size: size, shift: shift, at: date)
        } else {
            board.size = size
            board.shift = shift
        }
        model.board = board
        moveChrome(at: animated ? date : nil)
        if dodgeHome != nil {
            var spots = markedSpots
            if let pointedSpot { spots.append(pointedSpot) }
            dodge(spots, at: date)
        }
    }

    /// Everything an ink covers, its label included.
    private static func extent(of ink: CursorInk) -> CGRect {
        // Only what shows: a curve running off its graph is cut there.
        var box = ink.clip.map { ink.bounds.intersection($0) } ?? ink.bounds
        if box.isNull { box = CGRect(origin: ink.start, size: .zero) }
        if let label = ink.label { box = box.union(label.frame.insetBy(dx: -6, dy: -3)) }
        for mark in ink.marks where mark.text != nil {
            box = box.union(CGRect(x: mark.point.x - 30, y: mark.point.y - 10, width: 60, height: 20))
        }
        return box
    }

    /// The biggest the board can get on this screen, in units.
    private func largestBoard(_ board: CursorBoard) -> CGSize {
        CGSize(width: max(CursorBoard.standard.width, (model.canvas.width - 48) / board.unit),
               height: max(CursorBoard.standard.height, (model.canvas.height - 24 - Self.belowBoard) / board.unit))
    }

    /// Where a board of `size` sits: centered across unless it was dragged (or moved aside), and on screen either
    /// way. One you've pushed partly off the screen on purpose stays where you put it.
    private func fittedShift(_ board: CursorBoard, size: CGSize, scale: CGFloat? = nil) -> CGSize {
        let canvas = model.canvas
        let scale = scale ?? board.scale
        let width = size.width * board.unit * scale, height = size.height * board.unit * scale
        var x = board.origin.x + board.shift.width, y = board.origin.y + board.shift.height
        if !board.dragged && dodgeHome == nil { x = (canvas.width - width) / 2 }
        let was = board.rect
        let wasOnScreen = was.minX >= 23 && was.maxX <= canvas.width - 23 && was.minY >= 23
        if wasOnScreen || !board.dragged {
            x = max(24, min(x, canvas.width - 24 - width))
            y = max(24, min(y, canvas.height - (scale < 1 ? 24 : Self.belowBoard) - height))
        }
        return CGSize(width: x - board.origin.x, height: y - board.origin.y)
    }

    // MARK: Getting out of the way

    /// What Cursor has marked on the screen and is still showing, in overlay points.
    private var markedSpots: [CGRect] {
        model.inks.filter { !$0.onBoard && $0.fadeAt == nil && !$0.placeholder }.map { Self.extent(of: $0) }
    }

    /// The model can't see its own marks (they aren't in its screenshots), so a new answer's marks replace the last
    /// question's, and a mark drawn again over one still showing replaces it rather than doubling up.
    private func makeWay(for fresh: [CursorInk], at date: Date) {
        var faded = false
        for index in model.inks.indices {
            let old = model.inks[index]
            guard !old.onBoard, old.fadeAt == nil, !old.placeholder, old.begin < date else { continue }
            let earlier = old.begin < turnBegan
            let same = fresh.contains { new in
                guard new.kind == old.kind else { return false }
                let a = Self.extent(of: new), b = Self.extent(of: old)
                let overlap = a.intersection(b)
                guard !overlap.isNull else { return false }
                return overlap.width * overlap.height > 0.7 * max(a.width * a.height, b.width * b.height)
            }
            if earlier || same {
                model.inks[index].fadeAt = date
                faded = true
            }
        }
        if faded { scheduleSweep(after: date.addingTimeInterval(0.34)) }
    }

    /// Moves the board off `spots` (marks on the screen, or where Cursor points) so you can see what it's talking
    /// about: aside at full size if there's room, else shrunk into the clearest place. It comes back once they're
    /// gone, unless you move it yourself.
    private func dodge(_ spots: [CGRect], at date: Date) {
        guard !staysPut, var board = model.openBoard else { return }
        let pad: CGFloat = 12
        let avoid = spots.filter { !$0.isNull && !$0.isInfinite }.map { $0.insetBy(dx: -pad, dy: -pad) }
        let now = board.rect
        guard avoid.contains(where: { $0.intersects(now) }), let place = clearPlace(for: board, avoiding: avoid) else { return }
        if dodgeHome == nil { dodgeHome = (board.shift, board.scale) }
        board.change(size: board.size, shift: CGSize(width: place.rect.minX - board.origin.x, height: place.rect.minY - board.origin.y),
                     scale: place.scale, at: date)
        model.board = board
        settle(board, at: date)
    }

    /// The board's best spot clear of `avoid`: the nearest at the biggest size that fits.
    private func clearPlace(for board: CursorBoard, avoiding avoid: [CGRect]) -> (rect: CGRect, scale: CGFloat)? {
        let canvas = model.canvas
        guard canvas.width > 100, canvas.height > 100 else { return nil }
        let margin: CGFloat = 16
        let now = board.rect
        let full = CGSize(width: board.size.width * board.unit, height: board.size.height * board.unit)
        let union = avoid.reduce(CGRect.null) { $0.union($1) }
        let biggest = max(board.scale, dodgeHome?.scale ?? 1)
        for scale in [1, 0.86, 0.74, 0.64, 0.55, 0.47, 0.4, 0.34] as [CGFloat] where scale <= biggest + 0.001 {
            let w = full.width * scale, h = full.height * scale
            guard w <= canvas.width - 2 * margin, h <= canvas.height - 2 * margin else { continue }
            var spots = [CGPoint(x: union.minX - w, y: now.minY), CGPoint(x: union.maxX, y: now.minY),
                         CGPoint(x: now.minX, y: union.minY - h), CGPoint(x: now.minX, y: union.maxY),
                         CGPoint(x: margin, y: margin), CGPoint(x: canvas.width - margin - w, y: margin),
                         CGPoint(x: margin, y: canvas.height - margin - h),
                         CGPoint(x: canvas.width - margin - w, y: canvas.height - margin - h)]
            // Beside each spot on its own too, so the board can sit between marks.
            for box in avoid {
                spots += [CGPoint(x: box.minX - w, y: now.minY), CGPoint(x: box.maxX, y: now.minY),
                          CGPoint(x: now.minX, y: box.minY - h), CGPoint(x: now.minX, y: box.maxY),
                          CGPoint(x: box.minX - w, y: box.minY - h), CGPoint(x: box.maxX, y: box.maxY),
                          CGPoint(x: box.minX - w, y: box.maxY), CGPoint(x: box.maxX, y: box.minY - h)]
            }
            var best: (rect: CGRect, cost: CGFloat)?
            for spot in spots {
                let rect = CGRect(x: min(max(spot.x, margin), canvas.width - margin - w),
                                  y: min(max(spot.y, margin), canvas.height - margin - h), width: w, height: h)
                guard !avoid.contains(where: { $0.intersects(rect) }) else { continue }
                let cost = hypot(rect.midX - now.midX, rect.midY - now.midY)
                if best.map({ cost < $0.cost }) ?? true { best = (rect, cost) }
            }
            if let best { return (best.rect, scale) }
        }
        // Nowhere clear: as small as it goes, in the corner farthest from what's marked.
        let scale: CGFloat = 0.34
        let w = full.width * scale, h = full.height * scale
        let corners = [CGPoint(x: margin, y: margin), CGPoint(x: canvas.width - margin - w, y: margin),
                       CGPoint(x: margin, y: canvas.height - margin - h), CGPoint(x: canvas.width - margin - w, y: canvas.height - margin - h)]
        let center = CGPoint(x: union.midX, y: union.midY)
        guard let corner = corners.max(by: { hypot($0.x + w / 2 - center.x, $0.y + h / 2 - center.y) < hypot($1.x + w / 2 - center.x, $1.y + h / 2 - center.y) })
        else { return nil }
        return (CGRect(origin: corner, size: CGSize(width: w, height: h)), scale)
    }

    /// Back where it was, once nothing it moved aside for is showing there.
    private func comeBack(at date: Date) {
        guard let home = dodgeHome, var board = model.openBoard else { return }
        var spots = markedSpots
        if let pointedSpot { spots.append(pointedSpot) }
        let back = CGRect(x: board.origin.x + home.shift.width, y: board.origin.y + home.shift.height,
                          width: board.size.width * board.unit * home.scale, height: board.size.height * board.unit * home.scale)
        guard !spots.contains(where: { $0.insetBy(dx: -12, dy: -12).intersects(back) }) else { return }
        dodgeHome = nil
        var fitted = board
        fitted.shift = home.shift
        fitted.scale = home.scale
        board.change(size: board.size, shift: fittedShift(fitted, size: board.size, scale: home.scale), scale: home.scale, at: date)
        model.board = board
        settle(board, at: date)
    }

    /// The board's shrink button: tucks it small into the nearest corner so you can see your screen, or brings it
    /// back to full size (marks on the screen it would cover go, since you want to read the board).
    func toggleBoardSize() {
        guard var board = model.openBoard else { return }
        let now = Date()
        let canvas = model.canvas
        let margin: CGFloat = 16
        let full = CGSize(width: board.size.width * board.unit, height: board.size.height * board.unit)
        dodgeHome = nil
        let rect: CGRect, scale: CGFloat
        if board.scale < 0.99 {
            scale = 1
            var corner = CGPoint(x: board.rect.midX - full.width / 2, y: board.rect.midY - full.height / 2)
            // Back where it was before it was made small, unless it's been moved since.
            if let tucked, abs(board.shift.width - tucked.small.width) < 1, abs(board.shift.height - tucked.small.height) < 1 {
                corner = CGPoint(x: board.origin.x + tucked.full.width, y: board.origin.y + tucked.full.height)
            }
            tucked = nil
            rect = CGRect(x: min(max(corner.x, 24), canvas.width - 24 - full.width),
                          y: min(max(corner.y, 24), canvas.height - Self.belowBoard - full.height),
                          width: full.width, height: full.height)
            var faded = false
            for index in model.inks.indices where !model.inks[index].onBoard && model.inks[index].fadeAt == nil
                && Self.extent(of: model.inks[index]).intersects(rect) {
                model.inks[index].fadeAt = now
                faded = true
            }
            if faded { scheduleSweep(after: now.addingTimeInterval(0.34)) }
        } else {
            scale = min(0.5, (canvas.width * 0.42) / full.width)
            let w = full.width * scale, h = full.height * scale
            let right = board.rect.midX > canvas.width / 2, low = board.rect.midY > canvas.height / 2
            rect = CGRect(x: right ? canvas.width - margin - w : margin, y: low ? canvas.height - margin - h : margin, width: w, height: h)
            tucked = (full: board.shift, small: CGSize(width: rect.minX - board.origin.x, height: rect.minY - board.origin.y))
        }
        board.change(size: board.size, shift: CGSize(width: rect.minX - board.origin.x, height: rect.minY - board.origin.y),
                     scale: scale, at: now)
        board.dragged = true
        model.board = board
        settle(board, at: now)
    }

    /// After the board moves or changes size on its own: its window, buttons and the chat follow.
    private func settle(_ board: CursorBoard, at date: Date) {
        chromeState.scale = board.scale
        moveChrome(at: date)
        keepAnimating(until: date.addingTimeInterval(CursorBoard.changeTime + 0.05))
    }

    // MARK: The board's window

    private func showChrome(at date: Date) {
        chromeState.saved = nil
        guard !offscreen else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, date.timeIntervalSinceNow)) { [weak self] in
            guard let self, let board = self.model.openBoard, let screen = self.display?.screen ?? NSScreen.main else { return }
            let panel = self.chrome ?? self.makeChrome()
            panel.setFrame(Self.screenRect(board.rect, on: screen), display: true)
            panel.orderFrontRegardless()
            self.placeChat(animated: true)
        }
    }

    /// Follows the board when it grows (with it, at `date`) or moves (at once, when `date` is nil).
    private func moveChrome(at date: Date?) {
        guard let chrome, let board = model.openBoard, let screen = display?.screen ?? NSScreen.main else { return }
        let frame = Self.screenRect(board.rect, on: screen)
        guard let date, date > Date() else {
            chrome.setFrame(frame, display: true)
            placeChat(animated: false)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, date.timeIntervalSinceNow)) { [weak self] in
            NSAnimationContext.runAnimationGroup { context in
                context.duration = CursorBoard.changeTime
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                chrome.animator().setFrame(frame, display: true)
            }
            self?.placeChat(animated: true)
        }
    }

    private func hideChrome() {
        chrome?.orderOut(nil)
        chromeState.saved = nil
        startTimeline(knobs: [])
        placeChat(animated: true)
    }

    /// While Cursor clicks for you, clicks go through the board to the app (the model can't see the board), and the
    /// chat box closes so the keys Cursor types reach the app rather than the box.
    func passThrough(_ on: Bool) {
        chrome?.ignoresMouseEvents = on
        guard on else { return }
        closeChat()
        // A clicked board has the keyboard: hand it back to the app before Cursor types.
        if let chrome, chrome.isKeyWindow { chrome.handBack(nil) }
    }

    private func makeChrome() -> CursorBoardPanel {
        let panel = CursorBoardPanel(
            state: chromeState,
            step: { [weak self] delta in self?.onStep?(delta) },
            quiz: { [weak self] in self?.onQuiz?() },
            replay: { [weak self] in self?.onReplay?() },
            save: { [weak self] in self?.saveBoard() },
            copy: { [weak self] in self?.copyBoard() },
            resize: { [weak self] in self?.toggleBoardSize() },
            close: { [weak self] in
                guard let self else { return }
                if let onClose = self.onClose { onClose() } else { self.closeBoard() }
            },
            play: { [weak self] in self?.playOrPause() },
            scrub: { [weak self] progress in self?.scrub(to: progress) },
            turn: { [weak self] name, value in self?.turnKnob(name, to: value) },
            dragBegan: { [weak self] in self?.dragStart = self?.model.board?.shift },
            dragged: { [weak self] delta in self?.drag(by: delta) })
        chrome = panel
        return panel
    }

    private func drag(by delta: CGSize) {
        guard let start = dragStart, var board = model.openBoard, let screen = display?.screen ?? NSScreen.main else { return }
        // Put somewhere by hand: it stays there, even once the marks it moved aside for are gone.
        dodgeHome = nil
        let canvas = model.canvas
        let width = board.rect.width
        // Keep enough of it on screen to grab again, header included.
        let x = min(max(board.origin.x + start.width + delta.width, 80 - width), canvas.width - 80)
        let y = min(max(board.origin.y + start.height + delta.height, 0), canvas.height - 60)
        board.move(to: CGSize(width: x - board.origin.x, height: y - board.origin.y))
        model.board = board
        chrome?.setFrame(Self.screenRect(board.rect, on: screen), display: true)
        placeChat(animated: false)
    }

    // MARK: The board's timeline and knobs

    /// What moves on the board: shapes that follow t or a knob.
    private var boardLives: [CursorLive] {
        model.inks.compactMap { $0.onBoard && $0.fadeAt == nil ? $0.live : nil }
    }

    /// A new drawing: nothing played yet, and only its own knobs, at their starting values.
    private func startTimeline(knobs: [CursorKnobs.Knob]) {
        playToken += 1
        chromeState.animated = false
        chromeState.clock = nil
        chromeState.held = nil
        chromeState.playing = false
        CursorKnobs.start(with: knobs)
        chromeState.knobs = Array(CursorKnobs.all.suffix(CursorKnobs.most))
    }

    /// The timeline shows it playing until `end`.
    private func playing(until end: Date) {
        playToken += 1
        let token = playToken
        chromeState.playing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, end.timeIntervalSinceNow) + 0.05) { [weak self] in
            guard let self, self.playToken == token else { return }
            self.chromeState.playing = false
        }
    }

    /// Holds everything that moves at one point of its sweep (0 to 1), as you drag the timeline.
    func scrub(to progress: Double) {
        let point = min(1, max(0, progress))
        playToken += 1
        chromeState.playing = false
        chromeState.held = point
        chromeState.saved = nil
        for live in boardLives { live.held = point }
        keepAnimating(until: Date().addingTimeInterval(0.25))
    }

    /// Plays the board's animation from where the timeline is (from the start, once it's at the end), or pauses it.
    func playOrPause() {
        let now = Date()
        if chromeState.playing {
            scrub(to: chromeState.progress(at: now))
            return
        }
        let lives = boardLives
        guard !lives.isEmpty else { return }
        var from = chromeState.held ?? 1
        if from >= 0.999 { from = 0 }
        let length = max(1.5, lives.map(\.duration).max() ?? 3)
        let begin = now.addingTimeInterval(-from * length)
        for live in lives {
            live.held = nil
            live.even = true
            live.begin = begin
            live.duration = length
        }
        chromeState.held = nil
        chromeState.saved = nil
        chromeState.clock = CursorClock(begin: begin, duration: length, eased: false)
        playing(until: begin.addingTimeInterval(length))
        keepAnimating(until: begin.addingTimeInterval(length))
    }

    /// Turns a knob: everything drawn with it follows.
    func turnKnob(_ name: String, to value: Double) {
        guard CursorKnobs.turn(name, to: value) != nil else { return }
        chromeState.knobs = Array(CursorKnobs.all.suffix(CursorKnobs.most))
        chromeState.saved = nil
        keepAnimating(until: Date().addingTimeInterval(0.25))
    }

    // MARK: Stepping through a lesson

    var canStepBack: Bool { boardSteps.count > 1 }

    /// The whole lesson on the board, including steps you've stepped back past.
    var allSteps: [[String: Any]] { lessonSteps ?? boardSteps }

    /// The lesson's next step, while you're stepping back through it.
    var nextLessonStep: [String: Any]? {
        guard let lessonSteps, boardSteps.count < lessonSteps.count else { return nil }
        return lessonSteps[boardSteps.count]
    }

    /// Back one step, at once.
    func stepBack() {
        guard canStepBack else { return }
        showSteps(boardSteps.count - 1)
    }

    /// The board as it was `count` steps into its lesson, drawn at once: no pen, no narration.
    func showSteps(_ count: Int) {
        let all = lessonSteps ?? boardSteps
        guard model.openBoard != nil, count >= 1, count <= all.count else { return }
        let now = Date()
        model.pen = []
        drawingEnds = now
        instantClock = now.addingTimeInterval(-3600)
        for (index, step) in all.prefix(count).enumerated() {
            var step = step
            if index == 0 {
                step["clear"] = true
                step["board"] = true
            }
            draw(CursorDrawSpec(json: step))
        }
        instantClock = nil
        drawingEnds = now
        lessonSteps = all.count > count ? all : nil
        updateStepButtons()
        keepAnimating(until: now.addingTimeInterval(0.4))
    }

    /// A new question or drawing: the board is what's on it now, with nothing left to step forward to.
    func endStepping() {
        guard lessonSteps != nil else { return }
        lessonSteps = nil
        updateStepButtons()
    }

    private func updateStepButtons() {
        let total = lessonSteps?.count ?? boardSteps.count
        if chromeState.canBack != (boardSteps.count > 1) { chromeState.canBack = boardSteps.count > 1 }
        if chromeState.canForward != (boardSteps.count < total) { chromeState.canForward = boardSteps.count < total }
    }

    /// Video export: leaves `seconds` before the next step starts, so its narration can be read.
    func hold(for seconds: TimeInterval) {
        drawingEnds = max(drawingEnds, Date()).addingTimeInterval(seconds)
    }

    // MARK: The chat box

    /// Opens the chat box under the board, or low on the screen, with the caret in it.
    func openChat(on display: CursorDisplay, placeholder: String = CursorChatState.ask) {
        if self.display == nil || model.canvas == .zero { self.display = display; place(on: display) }
        guard let (frame, top) = chatFrame() else { return }
        let box = chatBox ?? {
            let box = CursorChatBox()
            box.onSubmit = { [weak self] text in self?.onAsk?(text) }
            chatBox = box
            return box
        }()
        box.open(at: frame, anchorTop: top, placeholder: placeholder)
    }

    func closeChat() {
        chatBox?.close()
    }

    /// Keeps the chat box under the board as it grows, moves or goes away.
    private func placeChat(animated: Bool) {
        guard let box = chatBox, box.isOpen, let (frame, top) = chatFrame() else { return }
        box.move(to: frame, anchorTop: top, animated: animated)
    }

    /// The chat box's window: centred under the board below its caption, else near the bottom of the screen.
    private func chatFrame() -> (NSRect, Bool)? {
        guard let screen = display?.screen ?? NSScreen.main else { return nil }
        let canvas = model.canvas == .zero ? screen.frame.size : model.canvas
        let size = CursorChatBox.size
        let width = min(size.width, canvas.width - 24)
        var rect: CGRect
        var top = true
        if let board = model.openBoard {
            let under = board.rect
            rect = CGRect(x: under.midX - width / 2, y: min(under.maxY + 66, canvas.height - size.height), width: width, height: size.height)
        } else {
            rect = CGRect(x: (canvas.width - width) / 2, y: canvas.height - size.height - 8, width: width, height: size.height)
            top = false
        }
        rect.origin.x = min(max(rect.minX, 12), canvas.width - width - 12)
        return (Self.screenRect(rect, on: screen), top)
    }

    /// An overlay rect (top-left origin) in Cocoa screen coordinates.
    static func screenRect(_ rect: CGRect, on screen: NSScreen) -> NSRect {
        NSRect(x: screen.frame.minX + rect.minX, y: screen.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
    }

    // MARK: What's on the board

    /// Cursor's own windows are left out of its screenshots (so it sees your screen as you do), which means it can't
    /// see its board or the marks it left. This tells it where they are, in screenshot pixels, so it doesn't mark
    /// the same thing twice or talk about the board as if it weren't there. Nil when nothing of Cursor's is up.
    func screenSummary() -> String? {
        guard let display else { return nil }
        func px(_ rect: CGRect) -> String {
            let a = display.pixel(CGPoint(x: rect.minX + display.bounds.minX, y: rect.minY + display.bounds.minY))
            let b = display.pixel(CGPoint(x: rect.maxX + display.bounds.minX, y: rect.maxY + display.bounds.minY))
            return "[\(Int(a.x)), \(Int(a.y)), \(Int(b.x)), \(Int(b.y))]"
        }
        var lines: [String] = []
        if let board = model.openBoard {
            let size = board.scale < 0.99 ? ", shrunk to \(Int((board.scale * 100).rounded()))%" : ""
            lines.append("Your board is on the screen at \(px(board.rect))\(size). The screenshot shows what's under it, not the board. "
                         + "Mark things on the screen where they really are, even under the board: it moves aside for your marks.")
        }
        var order: [String] = []
        var marks: [String: (kind: String, words: String?, box: CGRect)] = [:]
        for ink in model.inks where !ink.onBoard && ink.fadeAt == nil && !ink.placeholder {
            let key = ink.tag ?? ink.id.uuidString
            let words = ink.label?.text ?? ink.text?.string
            if let known = marks[key] {
                marks[key] = (known.kind, known.words ?? words, known.box.union(Self.extent(of: ink)))
            } else {
                order.append(key)
                marks[key] = (ink.kind, words, Self.extent(of: ink))
            }
        }
        let parts = order.prefix(16).compactMap { key -> String? in
            guard let mark = marks[key] else { return nil }
            var part = (key.count < 30 ? "\(key) " : "") + "\(mark.kind) \(px(mark.box))"
            if let words = mark.words, !words.isEmpty { part += " “\(words.prefix(40))”" }
            return part
        }
        if !parts.isEmpty {
            lines.append("Your marks still on the screen (not in the screenshot): " + parts.joined(separator: "; ")
                         + ". They're still there: don't draw them again. New marks from this answer replace them.")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// The open board, described for the brain so a follow-up can build on it: its size and room to grow, its
    /// graphs and named parts, the space used, and where the user's pointer is on it. Nil without a board.
    func boardSummary(pointer: CGPoint?) -> String? {
        guard let board = model.openBoard else { return nil }
        func n(_ value: CGFloat) -> Int { Int(value.rounded()) }
        func units(_ rect: CGRect) -> String {
            let x0 = (rect.minX - board.origin.x) / board.unit, y0 = (rect.minY - board.origin.y) / board.unit
            let x1 = (rect.maxX - board.origin.x) / board.unit, y1 = (rect.maxY - board.origin.y) / board.unit
            return "[\(n(x0)), \(n(y0)), \(n(x1)), \(n(y1))]"
        }
        let cap = largestBoard(board)
        var lines = ["The board is open\(board.title.map { ": \"\($0)\"" } ?? ""): \(n(board.size.width))×\(n(board.size.height)) units "
                     + "(it grows to fit, up to \(n(cap.width))×\(n(cap.height)))."]
        let graphs = model.boardRegistry.axes.sorted { $0.key < $1.key }.map { id, frame in
            "\(id) [\(n(frame.rect.minX)), \(n(frame.rect.minY)), \(n(frame.rect.maxX)), \(n(frame.rect.maxY))] x \(CursorMath.label(frame.x.lo))…\(CursorMath.label(frame.x.hi)), y \(CursorMath.label(frame.y.lo))…\(CursorMath.label(frame.y.hi))"
        }
        if !graphs.isEmpty { lines.append("Graphs: " + graphs.joined(separator: "; ") + ".") }
        // What each step said and labeled, so a board reopened from a saved drawing can be talked about too.
        let story = boardSteps.prefix(14).enumerated().map { index, step -> String in
            var bits: [String] = []
            if let say = step["say"] as? String, !say.isEmpty { bits.append("“\(say)”") }
            let words = (step["shapes"] as? [[String: Any]] ?? []).flatMap { shape in
                ["text", "label"].compactMap { key in (shape[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            }
            if !words.isEmpty { bits.append("labels: " + words.prefix(14).joined(separator: ", ")) }
            return "\(index + 1). " + (bits.isEmpty ? "shapes only" : bits.joined(separator: "; "))
        }
        if !story.isEmpty { lines.append("Its steps so far: " + story.joined(separator: " ") + ".") }
        var order: [String] = []
        var named: [String: (kind: String, box: CGRect)] = [:]
        var used = CGRect.null
        for ink in model.inks where ink.onBoard && ink.fadeAt == nil && !ink.placeholder {
            // What shows: a curve running off its graph is cut there.
            let shown = ink.clip.map { ink.bounds.intersection($0) } ?? ink.bounds
            guard !shown.isNull else { continue }
            used = used.union(shown)
            guard let tag = ink.tag, model.boardRegistry.axes[tag] == nil else { continue }
            if let known = named[tag] {
                named[tag] = (known.kind, known.box.union(shown))
            } else {
                order.append(tag)
                named[tag] = (ink.kind, shown)
            }
        }
        let parts = order.prefix(40).compactMap { id in named[id].map { "\(id) (\($0.kind)) \(units($0.box))" } }
        if !parts.isEmpty { lines.append("Named: " + parts.joined(separator: "; ") + ".") }
        if !used.isNull { lines.append("Drawn so far within \(units(used)).") }
        if let pointer, let display {
            let local = display.local(pointer)
            if let spot = board.units(of: local) {
                let logical = board.logical(local)
                func distance(_ box: CGRect) -> CGFloat {
                    hypot(max(box.minX - logical.x, 0, logical.x - box.maxX), max(box.minY - logical.y, 0, logical.y - box.maxY))
                }
                let nearest = order.compactMap { id in named[id].map { (id, distance($0.box)) } }.min { $0.1 < $1.1 }
                var line = "The user's pointer is on the board at [\(n(spot.x)), \(n(spot.y))]"
                if let nearest, nearest.1 < 40 { line += ", \(nearest.1 < 2 ? "on" : "next to") \(nearest.0)" }
                lines.append(line + ": \"this\" or \"here\" probably means that spot.")
            }
        }
        let knobs = chromeState.knobs
        if !knobs.isEmpty {
            lines.append("Knobs the user can turn on the board, as they are now: " + knobs.map { knob in
                "\(knob.name) = \(CursorMath.label(knob.value, decimals: knob.decimals)) (\(CursorMath.label(knob.low))…\(CursorMath.label(knob.high)), "
                    + "started at \(CursorMath.label(knob.start, decimals: knob.decimals)))"
            }.joined(separator: "; ") + ".")
        }
        if chromeState.animated, let held = chromeState.held {
            lines.append("The user dragged the board's timeline and left it \(Int((held * 100).rounded()))% of the way through.")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Saving

    /// The board as it will look once everything on it is drawn, unshifted, as a view to render.
    func boardPicture() -> CursorBoardPicture? {
        guard let board = model.openBoard else { return nil }
        return CursorBoardPicture(board: board.flattened, inks: model.inks.filter { $0.onBoard && $0.fadeAt == nil }, moves: model.moves)
    }

    /// The finished board as a PNG at twice its size, light or dark as the Mac is.
    private func boardPNG() -> Data? {
        guard let picture = boardPicture() else { return nil }
        let appearance = NSApp.effectiveAppearance
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        var png: Data?
        appearance.performAsCurrentDrawingAppearance {
            let renderer = ImageRenderer(content: picture.environment(\.colorScheme, dark ? .dark : .light))
            renderer.scale = 2
            if let image = renderer.cgImage {
                png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
            }
        }
        return png
    }

    /// Puts the board on the clipboard as a picture, to paste into notes, a doc or a message.
    func copyBoard() {
        guard let png = boardPNG() else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.declareTypes([.png, .tiff], owner: nil)
        pasteboard.setData(png, forType: .png)
        if let tiff = NSImage(data: png)?.tiffRepresentation { pasteboard.setData(tiff, forType: .tiff) }
        chromeState.copied = true
        let state = chromeState
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { state.copied = false }
    }

    /// Saves the board as a picture (and its steps, to show it again later) without asking where.
    @discardableResult
    func saveBoard() -> URL? {
        guard let board = model.openBoard, let png = boardPNG() else { return nil }
        do {
            let url = try CursorLibrary.save(title: board.title, steps: boardSteps, png: png)
            chromeState.saved = url
            return url
        } catch {
            Log.error("Cursor: couldn't save the drawing: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: Showing and hiding

    /// Dissolves the cursor. A drawing stays (so you can finish reading it) until `clearDrawings()`.
    func dismiss(after delay: TimeInterval = 0) {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.model.target = nil
            self.model.caption = nil
            withAnimation(.easeIn(duration: 0.24)) { self.model.shown = false }
            let out = DispatchWorkItem { [weak self] in
                guard let self, !self.model.shown else { return }
                self.model.glide = nil
                self.model.pen = []
                self.orderOutIfIdle()
            }
            self.hideWork = out
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.36, execute: out)
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func orderOutIfIdle() {
        guard !model.shown, !model.hasDrawings else { return }
        panel?.orderOut(nil)
        model.ripples = []
        model.animating = false
    }

    /// Runs the display-synced clock until `end`, then lets it rest so an idle Cursor costs nothing.
    private func keepAnimating(until end: Date) {
        if !model.animating { model.animating = true }
        guard end > animatingUntil else { return }
        animatingUntil = end
        animateWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, Date() >= self.animatingUntil else { return }
            self.model.animating = false
        }
        animateWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, end.timeIntervalSinceNow) + 0.02, execute: work)
    }

    private func place(on display: CursorDisplay) {
        guard let screen = display.screen ?? NSScreen.main else { return }
        if panel == nil {
            let panel = CursorPanel(frame: screen.frame)
            panel.contentView = NSHostingView(rootView: CursorOverlayView(model: model))
            self.panel = panel
        }
        if panel?.frame != screen.frame { panel?.setFrame(screen.frame, display: true) }
        model.canvas = screen.frame.size
    }
}

// MARK: - SwiftUI

/// Everything Cursor shows on one display, drawn from a single clock: the board and drawings, click ripples,
/// the click target, and the cursor itself.
struct CursorOverlayView: View {
    @ObservedObject var model: CursorOverlayModel

    var body: some View {
        let ticking = model.animating || model.target != nil
        TimelineView(.animation(minimumInterval: nil, paused: !ticking)) { timeline in
            let date = model.frozen ?? (ticking ? timeline.date : Date())
            let point = model.currentPosition(at: date)
            let docked = model.hasDrawings
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in
                    CursorRenderer.render(board: model.board, inks: model.inks, moves: model.moves, at: date, in: &context)
                    CursorEffects.render(pop: model.pop, ripples: model.ripples, target: model.target, at: date, in: &context)
                }
                CursorPointer(model: model, docked: docked,
                           flipX: point.x > model.canvas.width - 340, flipY: point.y > model.canvas.height - 170)
                    .offset(x: point.x - CursorPointer.tip.x, y: point.y - CursorPointer.tip.y)
                if docked, let caption = model.caption, model.shown {
                    let dock = dockPoint(at: date)
                    CursorDockedCaption(text: caption)
                        .frame(width: 640, alignment: .top)
                        .offset(x: dock.x - 320, y: dock.y)
                }
            }
        }
        .frame(width: model.canvas.width, height: model.canvas.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Captions sit still under the board (or at the bottom of the screen) while Cursor draws, so you can read them.
    private func dockPoint(at date: Date) -> CGPoint {
        if let board = model.openBoard {
            let rect = board.frame(at: date).rect
            let below = rect.maxY + 14
            return CGPoint(x: rect.midX, y: below + 70 < model.canvas.height ? below : rect.maxY - 72)
        }
        return CGPoint(x: model.canvas.width / 2, y: model.canvas.height - 120)
    }
}

/// The cursor: a paper arrowhead outlined in ink (no tail, so it never reads as your own pointer) with an
/// ink capsule beside it, like the pill, saying what Cursor is doing. A caption of what it's saying hangs below.
struct CursorPointer: View {
    @ObservedObject var model: CursorOverlayModel
    var docked = false
    var flipX = false
    var flipY = false

    /// Where the arrow's tip sits inside this view.
    static let tip = CGPoint(x: 3, y: 3)

    var body: some View {
        ZStack(alignment: .topLeading) {
            CursorArrow()
                .fill(Hairline.paper)
                .overlay(CursorArrow().stroke(Hairline.ink, style: StrokeStyle(lineWidth: 1.6, lineJoin: .round)))
                .frame(width: 19, height: 19)
                .offset(x: Self.tip.x, y: Self.tip.y)
            VStack(alignment: flipX ? .trailing : .leading, spacing: 6) {
                if flipY, !docked, let caption = model.caption { CursorCaptionBubble(text: caption) }
                if showsLabel { CursorLabel(status: model.status, levels: model.levels) }
                if !flipY, !docked, let caption = model.caption { CursorCaptionBubble(text: caption) }
            }
            .fixedSize()
            .frame(width: 320, alignment: flipX ? .trailing : .leading)
            .offset(x: flipX ? -320 - 6 : 20, y: flipY ? -10 - captionAllowance : 20)
        }
        .scaleEffect(model.shown ? 1 : 0.35, anchor: UnitPoint(x: 0.02, y: 0.02))
        .blur(radius: model.shown ? 0 : 5)
        .opacity(model.shown ? 1 : 0)
    }

    /// While Cursor draws and talks, its pointer is just the pen: the words are in the docked caption, and a chip
    /// beside the pen would cover the drawing.
    private var showsLabel: Bool {
        if docked, case .speaking = model.status { return false }
        return true
    }

    /// Room above the arrow for the label and caption when they flip upward near the bottom edge.
    private var captionAllowance: CGFloat { model.caption == nil || docked ? 18 : 100 }
}

private struct CursorCaptionBubble: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Hairline.font(13))
            .foregroundStyle(Hairline.ink)
            .lineSpacing(2)
            .lineLimit(5)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: 290, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Hairline.paperRaised))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Hairline.rule, lineWidth: 1))
    }
}

/// Subtitles while Cursor draws: centered, larger, still.
private struct CursorDockedCaption: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Hairline.font(15))
            .foregroundStyle(Hairline.ink)
            .lineSpacing(3)
            .lineLimit(4)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 600)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Hairline.paperRaised))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Hairline.rule, lineWidth: 1))
    }
}

/// Cursor's own pointer: a dart aimed up and to the left, symmetric about its diagonal, so it never reads as
/// your system cursor. The tip is the top-left corner.
struct CursorArrow: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + w * 0.30, y: rect.minY + h))
        path.addLine(to: CGPoint(x: rect.minX + w * 0.50, y: rect.minY + h * 0.50))
        path.addLine(to: CGPoint(x: rect.minX + w, y: rect.minY + h * 0.30))
        path.closeSubpath()
        return path
    }
}

/// The capsule beside the arrow: waveform while listening, dots while thinking, bars while talking,
/// a word or two while working.
private struct CursorLabel: View {
    let status: CursorStatus
    let levels: [CGFloat]

    var body: some View {
        content
            .frame(height: 22)
            .padding(.horizontal, 9)
            .background(Capsule(style: .continuous).fill(Hairline.ink))
            .animation(.spring(response: 0.3, dampingFraction: 0.82), value: status)
    }

    @ViewBuilder private var content: some View {
        switch status {
        case .listening:
            HStack(spacing: 2) {
                ForEach(levels.indices, id: \.self) { index in
                    Capsule().fill(Hairline.paper).frame(width: 2, height: 2.5 + min(1, levels[index] * 1.05) * 11)
                }
            }
            .animation(.linear(duration: 0.07), value: levels)
            .accessibilityLabel("Cursor is listening")
        case .thinking:
            CursorDots().accessibilityLabel("Cursor is thinking")
        case .speaking:
            CursorTalkBars().accessibilityLabel("Cursor is talking")
        case .acting(let text), .pointing(let text), .note(let text):
            word(text)
        case .waiting(let text):
            HStack(spacing: 6) {
                Circle().fill(Hairline.paper).frame(width: 5, height: 5)
                word(text)
            }
        }
    }

    private func word(_ text: String) -> some View {
        Text(text.isEmpty ? "Cursor" : text)
            .hairlineNav(.heavy)
            .lineLimit(1)
            .foregroundStyle(Hairline.paper)
            .frame(maxWidth: 240)
            .fixedSize()
    }
}

/// Thinking: three dots rising in turn.
private struct CursorDots: View {
    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            HStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { index in
                    let phase = sin((t * 2 * .pi / 0.9) - Double(index) * 0.9)
                    Circle()
                        .fill(Hairline.paper)
                        .frame(width: 4, height: 4)
                        .offset(y: -CGFloat(max(0, phase)) * 2.5)
                        .opacity(0.45 + 0.55 * max(0, phase))
                }
            }
            .frame(width: 20)
        }
    }
}

/// Talking: bars moving like a voice.
private struct CursorTalkBars: View {
    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2) {
                ForEach(0..<4, id: \.self) { index in
                    let wave = abs(sin(t * 7.3 + Double(index) * 1.7) * sin(t * 2.9 + Double(index)))
                    Capsule().fill(Hairline.paper).frame(width: 2, height: 3 + CGFloat(wave) * 9)
                }
            }
            .frame(width: 18)
        }
    }
}

/// The pop when Cursor appears, ripples where it clicks, and the ring where it wants you to click.
enum CursorEffects {
    static func render(pop: (point: CGPoint, at: Date)?, ripples: [CursorRipple], target: CGPoint?, at date: Date,
                       in context: inout GraphicsContext) {
        if let pop {
            let t = CursorEase.progress(date, pop.at, 0.55)
            if t > 0, t < 1 {
                let r = 4 + 30 * CursorEase.out(t)
                var c = context
                c.opacity = 0.9 * (1 - t)
                c.stroke(circle(pop.point, r), with: .color(Hairline.ink), lineWidth: 1.2)
            }
        }
        for ripple in ripples {
            for index in 0..<ripple.count {
                let t = CursorEase.progress(date, ripple.begin.addingTimeInterval(Double(index) * 0.12), 0.5)
                guard t > 0, t < 1 else { continue }
                let r = 3 + 20 * (1 - pow(1 - t, 2.4))
                var c = context
                c.opacity = 1 - t
                c.stroke(circle(ripple.point, r), with: .color(Hairline.paper), lineWidth: 4)
                c.stroke(circle(ripple.point, r), with: .color(Hairline.ink), lineWidth: 1.8)
            }
        }
        if let target {
            let t = CGFloat(date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4)
            context.stroke(circle(target, 15), with: .color(Hairline.paper), lineWidth: 5)
            context.stroke(circle(target, 15), with: .color(Hairline.ink), lineWidth: 2)
            var c = context
            c.opacity = 1 - t
            c.stroke(circle(target, 15 + 15 * CursorEase.out(t)), with: .color(Hairline.ink), lineWidth: 1.2)
        }
    }

    private static func circle(_ center: CGPoint, _ r: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
    }
}

// MARK: - The board's window

final class CursorChromeState: ObservableObject {
    /// Where the board was just saved, while it hasn't changed since.
    @Published var saved: URL?
    /// Just copied to the clipboard: the button shows a tick for a moment.
    @Published var copied = false
    /// Whether ‹ and › have a step to go to.
    @Published var canBack = false
    @Published var canForward = false
    /// The board's size on screen (1 is full size): its buttons shrink with it, though never too small to hit.
    @Published var scale: CGFloat = 1
    /// Whether something on the board moves with t: the timeline shows, to play it again or drag through it.
    @Published var animated = false
    /// When the board's animation runs, and where it's held after you drag the timeline.
    @Published var clock: CursorClock?
    @Published var held: Double?
    @Published var playing = false
    /// The knobs on the board.
    @Published var knobs: [CursorKnobs.Knob] = []

    /// Where the timeline is at `date`, 0 to 1.
    func progress(at date: Date) -> Double {
        if let held { return held }
        return clock?.progress(at: date) ?? 1
    }
}

/// When the board's animation plays: the first sweep eases in and out, as it was drawn; playing it again is even.
struct CursorClock {
    var begin: Date
    var duration: TimeInterval
    var eased: Bool

    func progress(at date: Date) -> Double {
        let linear = CursorEase.progress(date, begin, duration)
        return Double(eased ? CursorEase.stroke(linear) : linear)
    }
}

/// The board's own window. It lies over the board, so clicks on the board land here rather than in the app
/// behind, and it carries the board's buttons. Drag anywhere on the board to move it. Clicking the board (not a
/// button) gives it the keyboard without taking your app out of the front, so ← and → step through the lesson.
final class CursorBoardPanel: NSPanel {
    private var bar: NSView?
    private weak var chromeState: CursorChromeState?
    private var watching: AnyCancellable?

    /// ⌘C on the clicked board.
    private let copy: () -> Void

    init(state: CursorChromeState, step: @escaping (Int) -> Void, quiz: @escaping () -> Void, replay: @escaping () -> Void,
         save: @escaping () -> Void, copy: @escaping () -> Void, resize: @escaping () -> Void, close: @escaping () -> Void,
         play: @escaping () -> Void, scrub: @escaping (Double) -> Void, turn: @escaping (String, Double) -> Void,
         dragBegan: @escaping () -> Void, dragged: @escaping (CGSize) -> Void) {
        let size = NSRect(x: 0, y: 0, width: 400, height: 300)
        self.copy = copy
        super.init(contentRect: size, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        sharingType = CursorPanel.capturable ? .readOnly : .none
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let surface = CursorDragSurface(frame: size)
        surface.autoresizingMask = [.width, .height]
        surface.onBegin = dragBegan
        surface.onMove = dragged
        surface.onStep = step
        surface.wantsKeys = { [weak state] in state.map { $0.canBack || $0.canForward } ?? false }
        let buttons = CursorFirstMouseHostingView(rootView: CursorChromeButtons(state: state, step: step, quiz: quiz, replay: replay,
                                                                                save: save, copy: copy, resize: resize, close: close))
        buttons.frame = NSRect(x: size.width - CursorChromeButtons.width, y: 0, width: CursorChromeButtons.width, height: 40)
        buttons.autoresizingMask = [.minXMargin, .maxYMargin]
        surface.addSubview(buttons)
        // The timeline and knobs, along the bottom: there only while the board has something to play or turn.
        let bar = CursorFirstMouseHostingView(rootView: CursorTimelineBar(state: state, play: play, scrub: scrub, turn: turn))
        bar.isHidden = true
        surface.addSubview(bar)
        contentView = surface
        initialFirstResponder = surface
        self.bar = bar
        chromeState = state
        watching = state.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.layoutBar() }
        }
    }

    /// Sizes the bar to what it holds and the board's size, centered along the bottom.
    private func layoutBar() {
        guard let bar, let state = chromeState, let surface = contentView else { return }
        let natural = CursorTimelineBar.size(for: state)
        bar.isHidden = natural.width == 0
        guard natural.width > 0 else { return }
        let scale = CursorTimelineBar.scale(state)
        let size = CGSize(width: natural.width * scale, height: natural.height * scale)
        let bounds = surface.bounds
        bar.frame = CGRect(x: ((bounds.width - size.width) / 2).rounded(), y: (bounds.height - size.height - 12 * scale).rounded(),
                           width: size.width, height: size.height)
        bar.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin]
    }

    /// Only when the board was clicked on purpose: otherwise closing another of Whisper's windows could leave the
    /// keyboard here rather than in your app.
    private var takingKeys = false
    override var canBecomeKey: Bool { takingKeys }
    override var canBecomeMain: Bool { false }

    /// Self-checks turn this off: they mustn't type into whatever app is in front.
    static var relaysKeys = true

    /// Takes the keyboard (your app stays in front) so ← and → step through the lesson.
    func takeKeyboard() {
        takingKeys = true
        makeKey()
        if let surface = contentView { makeFirstResponder(surface) }
    }

    override func resignKey() {
        super.resignKey()
        takingKeys = false
    }

    /// Shortcuts belong to the app in front, whose menu bar is showing; but ⌘C on the clicked board copies it.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isKeyWindow, CursorDragSurface.step(for: event) == nil else { return false }
        if event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "c" {
            copy()
            return true
        }
        handBack(event)
        return true
    }

    /// Gives the keyboard back to the app in front and passes it the key that was pressed here, so typing after
    /// clicking the board isn't lost.
    func handBack(_ event: NSEvent?) {
        CursorKeys.handBack(from: self, event: event, relay: Self.relaysKeys)
    }
}

/// The board's timeline (play, pause, drag through the animation) and its knobs, in one bar along the bottom.
struct CursorTimelineBar: View {
    @ObservedObject var state: CursorChromeState
    let play: () -> Void
    let scrub: (Double) -> Void
    let turn: (String, Double) -> Void

    static let height: CGFloat = 40
    private static let track: CGFloat = 200
    private static let knobTrack: CGFloat = 104
    private static let valueWidth: CGFloat = 42

    /// Its size at full scale: nothing, when there's nothing to play or turn.
    static func size(for state: CursorChromeState) -> CGSize {
        var parts: [CGFloat] = []
        if state.animated { parts.append(26 + 8 + track) }
        for knob in state.knobs { parts.append(nameWidth(knob) + 8 + knobTrack + 8 + valueWidth) }
        guard !parts.isEmpty else { return .zero }
        return CGSize(width: parts.reduce(0, +) + CGFloat(parts.count - 1) * 20 + 28, height: height)
    }

    static func scale(_ state: CursorChromeState) -> CGFloat { max(0.62, min(1, state.scale)) }

    private static func nameWidth(_ knob: CursorKnobs.Knob) -> CGFloat {
        CGFloat(CursorKnobs.symbol(knob.name).count) * 9 + 8
    }

    var body: some View {
        let natural = Self.size(for: state)
        let scale = Self.scale(state)
        HStack(spacing: 20) {
            if state.animated {
                HStack(spacing: 8) {
                    Button(action: play) {
                        Image(systemName: state.playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 26, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Hairline.ink)
                    .help(state.playing ? "Pause" : "Play it again")
                    TimelineView(.animation(minimumInterval: nil, paused: !state.playing)) { context in
                        CursorTrack(progress: state.progress(at: context.date), scrub: scrub)
                    }
                    .frame(width: Self.track, height: 26)
                    .help("Drag through it")
                }
            }
            ForEach(state.knobs) { knob in
                HStack(spacing: 8) {
                    Text(CursorKnobs.symbol(knob.name))
                        .font(.custom("STIXTwoText-Italic_Medium-Italic", size: 18))
                        .foregroundStyle(Hairline.ink)
                        .frame(width: Self.nameWidth(knob))
                    CursorTrack(progress: (knob.value - knob.low) / (knob.high - knob.low)) { point in
                        turn(knob.name, knob.low + point * (knob.high - knob.low))
                    }
                    .frame(width: Self.knobTrack, height: 26)
                    Text(CursorMath.label(knob.value, decimals: knob.decimals))
                        .font(Hairline.font(12, .medium))
                        .monospacedDigit()
                        .foregroundStyle(Hairline.inkMuted)
                        .frame(width: Self.valueWidth, alignment: .leading)
                }
            }
        }
        .padding(.horizontal, 14)
        .frame(width: natural.width, height: natural.height)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Hairline.paperRaised))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Hairline.rule, lineWidth: 1))
        .scaleEffect(scale)
        .frame(width: natural.width * scale, height: natural.height * scale)
    }
}

/// A thin track with a dot you drag along: the board's timeline, or a knob.
struct CursorTrack: View {
    let progress: Double
    let scrub: (Double) -> Void

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let x = width * CGFloat(min(1, max(0, progress.isFinite ? progress : 0)))
            ZStack(alignment: .leading) {
                Capsule().fill(Hairline.ink.opacity(0.16)).frame(height: 2)
                Capsule().fill(Hairline.ink).frame(width: max(2, x), height: 2)
                Circle().fill(Hairline.ink).frame(width: 11, height: 11).offset(x: x - 5.5)
            }
            .frame(width: width, height: geometry.size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                scrub(Double(min(1, max(0, value.location.x / max(1, width)))))
            })
        }
    }
}

/// Keys pressed in one of Cursor's windows that belong to the app you're using.
enum CursorKeys {
    @MainActor static func handBack(from window: NSWindow, event: NSEvent?, relay: Bool) {
        let replay = event?.cgEvent?.copy()
        if window.isVisible {
            window.orderOut(nil)
            window.orderFrontRegardless()
        }
        if NSApp.isActive, NSWorkspace.shared.frontmostApplication?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            NSApp.deactivate()
        }
        // Sent again marked as Cursor's own, so a key that lands back here isn't relayed round and round.
        guard relay, let replay, replay.getIntegerValueField(.eventSourceUserData) != CursorHands.marker else { return }
        replay.setIntegerValueField(.eventSourceUserData, value: CursorHands.marker)
        replay.post(tap: .cghidEventTap)
    }
}

/// Catches clicks on the board and drags it.
final class CursorDragSurface: NSView {
    var onBegin: (() -> Void)?
    var onMove: ((CGSize) -> Void)?
    var onStep: ((Int) -> Void)?
    /// Whether a click should take the keyboard: only when there are steps to go through.
    var wantsKeys: (() -> Bool)?
    private var start: NSPoint?
    private var moved = false

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }
    /// Dragging the board leaves the keyboard where it was; a click takes it (see mouseUp).
    override var needsPanelToBecomeKey: Bool { false }

    /// ← or → with no modifiers: a step back or forward.
    static func step(for event: NSEvent) -> Int? {
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return nil }
        switch event.keyCode {
        case 123: return -1
        case 124: return 1
        default: return nil
        }
    }

    /// ← and → step through the lesson; any other key goes back to your app.
    override func keyDown(with event: NSEvent) {
        if let step = Self.step(for: event) {
            onStep?(step)
        } else {
            (window as? CursorBoardPanel)?.handBack(event)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        // All but clear: a fully clear pixel would let the click fall through to the app behind the board.
        NSColor(white: 0.5, alpha: 0.012).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 14, yRadius: 14).fill()
    }

    override func mouseDown(with event: NSEvent) {
        start = NSEvent.mouseLocation
        moved = false
        onBegin?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let now = NSEvent.mouseLocation
        if hypot(now.x - start.x, now.y - start.y) > 3 { moved = true }
        onMove?(CGSize(width: now.x - start.x, height: start.y - now.y))
    }

    override func mouseUp(with event: NSEvent) {
        start = nil
        if !moved, wantsKeys?() == true { (window as? CursorBoardPanel)?.takeKeyboard() }
    }
}

final class CursorFirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// Pressing a button leaves the keyboard where it was.
    override var needsPanelToBecomeKey: Bool { false }
}

/// Step back and forward, quiz, replay, save and close, in the board's header.
struct CursorChromeButtons: View {
    @ObservedObject var state: CursorChromeState
    let step: (Int) -> Void
    let quiz: () -> Void
    let replay: () -> Void
    let save: () -> Void
    let copy: () -> Void
    let resize: () -> Void
    let close: () -> Void

    static let width: CGFloat = 348

    var body: some View {
        HStack(spacing: 2) {
            Spacer(minLength: 0)
            icon("chevron.left", "Step back (←)", enabled: state.canBack) { step(-1) }
            icon("chevron.right", "Next step (→)", enabled: state.canForward) { step(1) }
            Rectangle().fill(Hairline.stone).frame(width: 1, height: 14).padding(.horizontal, 5)
            if let saved = state.saved {
                Button { NSWorkspace.shared.activateFileViewerSelecting([saved]) } label: {
                    Text("SAVED")
                        .font(Hairline.font(10, .heavy))
                        .tracking(0.22)
                        .foregroundStyle(Hairline.inkMuted)
                        .padding(.horizontal, 6)
                        .frame(height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Saved. Show it in Finder")
            }
            icon("questionmark", "Quiz me", action: quiz)
            icon("arrow.counterclockwise", "Replay", action: replay)
            icon(state.copied ? "checkmark" : "doc.on.doc", "Copy as a picture (⌘C)", action: copy)
            icon(state.saved == nil ? "arrow.down.to.line" : "checkmark", "Save", action: save)
            icon(state.scale < 0.99 ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left",
                 state.scale < 0.99 ? "Full size" : "Make it small", action: resize)
            icon("xmark", "Close (Esc)", action: close)
        }
        .padding(.trailing, 7)
        .frame(width: Self.width, height: 40)
        .scaleEffect(max(0.62, state.scale), anchor: .topTrailing)
    }

    private func icon(_ symbol: String, _ label: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(enabled ? Hairline.ink : Hairline.stone)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(CursorChromeButtonStyle())
        .disabled(!enabled)
        .help(label)
        .accessibilityLabel(label)
    }
}

private struct CursorChromeButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Hairline.stone.opacity(configuration.isPressed ? 0.9 : 0)))
    }
}

/// The board as a picture, finished, for saving.
struct CursorBoardPicture: View {
    let board: CursorBoard
    let inks: [CursorInk]
    let moves: [CursorMove]

    static let margin: CGFloat = 18

    var body: some View {
        let rect = board.rect
        Canvas { context, _ in
            context.translateBy(x: Self.margin - rect.minX, y: Self.margin - rect.minY)
            CursorRenderer.render(board: board, inks: inks, moves: moves, at: .distantFuture, in: &context)
        }
        .frame(width: rect.width + Self.margin * 2, height: rect.height + Self.margin * 2)
    }
}

// MARK: - Snapshots for checking the look (Whisper --render-cursor <folder>)

enum CursorSnapshots {
    @MainActor static func render(to folder: String) {
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let scale = CGFloat(Double(ProcessInfo.processInfo.environment["WHISPER_SNAPSHOT_SCALE"] ?? "") ?? 2)
        let states: [(String, CursorStatus, String?)] = [
            ("1-listening", .listening, nil),
            ("2-thinking", .thinking, nil),
            ("3-talking", .speaking, "The Effects panel is on the right. Open it, then search for Lumetri Color."),
            ("4-pointing", .pointing("Effects panel"), nil),
            ("5-waiting", .waiting("Click Export"), "Click Export to open the export settings."),
            ("6-acting", .acting("Typing"), nil),
        ]
        for dark in [false, true] {
            let suffix = dark ? "dark" : "light"
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
            let backdrop = dark ? Color(white: 0.16) : Color(white: 0.86)
            for (name, status, caption) in states {
                let model = CursorOverlayModel()
                model.shown = true
                model.status = status
                model.caption = caption
                model.levels = (0..<CursorOverlayModel.barCount).map { CGFloat(0.2 + 0.7 * abs(sin(Double($0) * 0.8))) }
                model.canvas = CGSize(width: 440, height: 240)
                model.position = CGPoint(x: 40, y: 30)
                if case .waiting = status { model.target = CGPoint(x: 40, y: 30) }
                let view = CursorOverlayView(model: model).background(backdrop).environment(\.colorScheme, dark ? .dark : .light)
                appearance.performAsCurrentDrawingAppearance { save(view, to: folder, name: "\(name)-\(suffix)", scale: scale) }
            }
            appearance.performAsCurrentDrawingAppearance {
                save(boardExample().background(backdrop).environment(\.colorScheme, dark ? .dark : .light),
                     to: folder, name: "7-board-\(suffix)", scale: scale)
                save(screenExample().background(backdrop).environment(\.colorScheme, dark ? .dark : .light),
                     to: folder, name: "8-markup-\(suffix)", scale: scale)
                save(demoExample().background(backdrop).environment(\.colorScheme, dark ? .dark : .light),
                     to: folder, name: "9-demo-\(suffix)", scale: scale)
                save(CursorCrewView(crew: CursorCrew.sample()).background(backdrop).environment(\.colorScheme, dark ? .dark : .light),
                     to: folder, name: "10-helpers-\(suffix)", scale: scale)
            }
            // The chat box holds a real text field, which only AppKit can draw: render its window's view.
            for (index, text) in ["", "Why is the sky blue at noon but red at sunset? And why not violet, if violet scatters even more?"].enumerated() {
                let state = CursorChatState()
                state.text = text
                state.anchorTop = true
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: CursorChatBox.size), styleMask: [.borderless],
                                      backing: .buffered, defer: false)
                window.appearance = appearance
                let host = NSHostingView(rootView: CursorChatField(state: state, submit: {}, close: {})
                    .background(backdrop).environment(\.colorScheme, dark ? .dark : .light))
                host.frame = NSRect(origin: .zero, size: CursorChatBox.size)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.15))
                if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: folder).appendingPathComponent("10-chat\(index)-\(suffix).png"))
                }
            }
            // The board with its buttons in the corner, as its own window lays them over it.
            let chrome = CursorChromeState()
            chrome.canBack = true
            chrome.animated = true
            chrome.held = 0.42
            chrome.knobs = CursorKnobs.read(["g": [1, 20, 9.8], "alpha": [0, 1.5, 0.9]])
            let size = NSSize(width: 900, height: 640)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = appearance
            let host = NSHostingView(rootView: ZStack(alignment: .topLeading) {
                boardExample()
                CursorChromeButtons(state: chrome, step: { _ in }, quiz: {}, replay: {}, save: {}, copy: {}, resize: {}, close: {})
                    .offset(x: 850 - CursorChromeButtons.width, y: 30)
                CursorTimelineBar(state: chrome, play: {}, scrub: { _ in }, turn: { _, _ in })
                    .offset(x: (size.width - CursorTimelineBar.size(for: chrome).width) / 2, y: size.height - 70)
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(backdrop).environment(\.colorScheme, dark ? .dark : .light))
            host.frame = NSRect(origin: .zero, size: size)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: folder).appendingPathComponent("11-buttons-\(suffix).png"))
            }
        }
    }

    /// The Pythagorean theorem on the board, the way Cursor would draw it.
    private static func boardExample() -> some View {
        let model = CursorOverlayModel()
        model.canvas = CGSize(width: 900, height: 640)
        let rect = CGRect(x: 50, y: 30, width: 800, height: 500)
        model.board = CursorBoard(rect: rect, title: "Pythagorean theorem", begin: .distantPast)
        let unit = rect.width / 1000
        let builder = CursorInkBuilder(map: { CGPoint(x: rect.minX + $0.x * unit, y: rect.minY + $0.y * unit) },
                                     unit: unit, onBoard: true, maxTextWidth: rect.width - 40)
        let json: [[String: Any]] = [
            ["type": "polygon", "points": [[360, 400], [540, 400], [360, 265]], "id": "triangle", "fill": "light"],
            ["type": "angle", "points": [[540, 400], [360, 400], [360, 265]], "right": true],
            ["type": "polygon", "points": [[360, 400], [540, 400], [540, 580], [360, 580]], "fill": "hatch"],
            ["type": "polygon", "points": [[360, 265], [360, 400], [225, 400], [225, 265]], "fill": "hatch"],
            ["type": "polygon", "points": [[360, 265], [540, 400], [675, 220], [495, 85]], "dashed": true],
            ["type": "text", "text": "a", "at": [450, 384]],
            ["type": "text", "text": "b", "at": [376, 332]],
            ["type": "text", "text": "c", "at": [440, 318]],
            ["type": "text", "text": "a²", "at": [450, 490], "size": "large"],
            ["type": "text", "text": "b²", "at": [292, 332], "size": "large"],
            ["type": "text", "text": "c²", "at": [517, 242], "size": "large"],
            ["type": "text", "text": "a² + b² = c²", "at": [830, 420], "size": "title"],
            ["type": "curve", "points": [[800, 380], [740, 300], [640, 250]], "arrow": "end"],
        ]
        model.inks = json.compactMap { CursorShapeSpec(json: $0) }.flatMap(builder.build)
        model.position = model.inks.last?.end ?? .zero
        model.shown = true
        model.status = .speaking
        model.caption = "Add the squares on the two short sides and you get exactly the square on the long side."
        return CursorOverlayView(model: model)
    }

    /// The dashboard's demo lesson, every step drawn, to check its geometry and labels.
    @MainActor private static func demoExample() -> some View {
        let model = CursorOverlayModel()
        model.canvas = CGSize(width: 900, height: 640)
        let rect = CGRect(x: 50, y: 30, width: 800, height: 500)
        model.board = CursorBoard(rect: rect, title: "Pythagorean theorem", begin: .distantPast)
        let unit = rect.width / 1000
        let builder = CursorInkBuilder(map: { CGPoint(x: rect.minX + $0.x * unit, y: rect.minY + $0.y * unit) },
                                     unit: unit, onBoard: true, maxTextWidth: rect.width - 40)
        let shapes = CursorController.demoSteps.flatMap { $0["shapes"] as? [[String: Any]] ?? [] }
        model.inks = shapes.compactMap { CursorShapeSpec(json: $0) }.flatMap(builder.build)
        model.position = model.inks.last?.end ?? .zero
        model.shown = true
        model.status = .speaking
        model.caption = CursorController.demoSteps.last?["say"] as? String
        return CursorOverlayView(model: model)
    }

    /// Marking up something on the screen: an outline, an arrow and a note.
    private static func screenExample() -> some View {
        let model = CursorOverlayModel()
        model.canvas = CGSize(width: 640, height: 300)
        let builder = CursorInkBuilder(map: { $0 }, unit: 1, onBoard: false, maxTextWidth: 520)
        let json: [[String: Any]] = [
            ["type": "highlight", "rect": [40, 60, 230, 110], "label": "Timeline"],
            ["type": "arrow", "points": [[420, 200], [250, 100]]],
            ["type": "text", "text": "Drag the clip here", "at": [440, 214], "align": "left"],
            ["type": "circle", "center": [540, 90], "radius": 28, "label": "Export"],
        ]
        model.inks = json.compactMap { CursorShapeSpec(json: $0) }.flatMap(builder.build)
        return CursorOverlayView(model: model)
    }

    /// Plays a lesson with no window, voice or model, and saves frames a third, two thirds and all the way
    /// through each step, so its drawings and sweeps can be checked by eye.
    @MainActor static func renderLesson(file: String, to folder: String) -> Bool {
        guard let data = FileManager.default.contents(atPath: file),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            FileHandle.standardError.write(Data("Can't read a lesson from \(file)\n".utf8))
            return false
        }
        let steps = (json as? [[String: Any]]) ?? (json as? [String: Any]).map(CursorDrawSpec.steps(from:)) ?? []
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let scale = CGFloat(Double(ProcessInfo.processInfo.environment["WHISPER_SNAPSHOT_SCALE"] ?? "") ?? 1)
        let overlay = CursorOverlayController()
        overlay.prepareOffscreen(CursorDisplay(id: CGMainDisplayID()))
        let model = overlay.model
        model.shown = true
        model.status = .speaking
        let start = Date()
        for (number, step) in steps.enumerated() {
            let spec = CursorDrawSpec(json: step)
            let begin = max(Date(), overlay.drawingEnds)
            overlay.draw(spec)
            let end = overlay.drawingEnds
            let length = end.timeIntervalSince(begin)
            print(String(format: "step %d: %.2fs to %.2fs, %d inks", number + 1, begin.timeIntervalSince(start),
                         end.timeIntervalSince(start), model.inks.count)
                  + (model.board.map { b in String(format: ", board at %.0f,%.0f %.0f×%.0f (scale %.2f)", b.rect.minX, b.rect.minY,
                                                   b.rect.width, b.rect.height, b.scale) } ?? ""))
            for (suffix, fraction) in [("a", 0.35), ("b", 0.7), ("c", 1.0)] {
                model.frozen = begin.addingTimeInterval(length * fraction + (fraction == 1 ? 0.05 : 0))
                model.caption = spec.say
                save(CursorOverlayView(model: model).background(Color(white: 0.86)), to: folder,
                     name: String(format: "step%02d-%@", number + 1, suffix), scale: scale)
            }
        }
        // What the save button would write, and what the brain would be told about the board.
        if let picture = overlay.boardPicture() { save(picture, to: folder, name: "saved-board", scale: 2) }
        let center = overlay.model.board.map { CGPoint(x: $0.rect.midX, y: $0.rect.midY) }
        let bounds = overlay.display?.bounds ?? .zero
        print(overlay.boardSummary(pointer: center.map { CGPoint(x: $0.x + bounds.minX, y: $0.y + bounds.minY) }) ?? "(no board)")
        // The board coming back once the screen marks it moved aside for are gone, then the shrink button
        // (WHISPER_DODGE_CHECK=1).
        if ProcessInfo.processInfo.environment["WHISPER_DODGE_CHECK"] == "1" {
            print("What Cursor is told about the screen:\n" + (overlay.screenSummary() ?? "(nothing)"))
            func shot(_ name: String) {
                model.frozen = Date().addingTimeInterval(1)
                model.caption = nil
                save(CursorOverlayView(model: model).background(Color(white: 0.86)), to: folder, name: name, scale: scale)
                if let b = model.board {
                    print(String(format: "%@: board at %.0f,%.0f %.0f×%.0f (scale %.2f); %d marks on screen", name, b.rect.minX, b.rect.minY,
                                 b.rect.width, b.rect.height, b.scale, model.inks.filter { !$0.onBoard && $0.fadeAt == nil }.count))
                }
            }
            overlay.clearMarkup()
            Thread.sleep(forTimeInterval: 0.4)
            overlay.sweep()
            shot("dodge-back")
            overlay.toggleBoardSize()
            shot("dodge-small")
            overlay.toggleBoardSize()
            shot("dodge-full")
        }
        // Dragging the timeline, turning a knob, playing it again (WHISPER_TIMELINE_CHECK=1).
        if ProcessInfo.processInfo.environment["WHISPER_TIMELINE_CHECK"] == "1" {
            func shot(_ name: String, ahead: TimeInterval = 1) {
                model.frozen = Date().addingTimeInterval(ahead)
                model.caption = nil
                save(CursorOverlayView(model: model).background(Color(white: 0.86)), to: folder, name: name, scale: scale)
                let state = overlay.chromeState
                print("\(name): timeline \(state.animated ? "shown" : "hidden"), at \(String(format: "%.2f", state.progress(at: model.frozen ?? Date()))), "
                      + "\(state.playing ? "playing" : "still"); knobs " + state.knobs.map { "\($0.name)=\($0.value)" }.joined(separator: " "))
            }
            // As you'd use it: once the drawing is done.
            RunLoop.main.run(until: overlay.drawingEnds.addingTimeInterval(0.15))
            shot("timeline-end", ahead: 0)
            overlay.scrub(to: 0.5)
            shot("timeline-half")
            if let knob = overlay.chromeState.knobs.first {
                overlay.turnKnob(knob.name, to: knob.low)
                shot("knob-low")
                overlay.turnKnob(knob.name, to: knob.high)
                shot("knob-high")
            }
            overlay.playOrPause()
            shot("timeline-replay", ahead: 0.4)
            print((overlay.boardSummary(pointer: nil) ?? "").components(separatedBy: "\n").filter { $0.hasPrefix("Knobs") || $0.contains("timeline") }
                .joined(separator: "\n"))
        }
        // Stepping back and forward through it, as ‹ and › do (WHISPER_STEPS_CHECK=1).
        if ProcessInfo.processInfo.environment["WHISPER_STEPS_CHECK"] == "1", steps.count > 1 {
            for (name, count) in [("back-1", steps.count - 1), ("back-all", 1), ("forward-all", steps.count)] {
                overlay.showSteps(count)
                model.frozen = Date().addingTimeInterval(0.5)
                model.caption = nil
                save(CursorOverlayView(model: model).background(Color(white: 0.86)), to: folder, name: name, scale: scale)
                print("\(name): showing \(overlay.boardSteps.count) of \(overlay.allSteps.count) steps; back \(overlay.canStepBack), "
                      + "next \(overlay.nextLessonStep != nil), buttons ‹ \(overlay.chromeState.canBack) › \(overlay.chromeState.canForward)")
            }
        }
        return true
    }

    @MainActor private static func save<V: View>(_ view: V, to folder: String, name: String, scale: CGFloat) {
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        guard let tiff = renderer.nsImage?.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }
}
