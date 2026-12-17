import AppKit

/// Cursor from start to finish. Hold fn and Control and talk: Cursor pops out next to your pointer and listens.
/// Let go: it looks at your screen and answers by drawing (and pointing and working when that's what's asked),
/// then dissolves. A drawing on the board stays until you close it, and questions about it build on it. Ask a
/// follow-up within three minutes, or while the board is up, and it remembers the conversation.
@MainActor
final class CursorController {
    enum Phase { case idle, listening, thinking, working }

    private(set) var phase: Phase = .idle {
        didSet { if phase != oldValue { onPhaseChange?(phase) } }
    }
    var onPhaseChange: ((Phase) -> Void)?
    var onNeedsSettings: (() -> Void)?

    let overlay = CursorOverlayController()
    private let voice = CursorVoice()
    private let recorder = AudioRecorder()
    private let settings = AppSettings.shared
    private var live: LiveTranscriber?
    private var display: CursorDisplay?
    private var pressStart = Date()
    private var session = 0
    private var task: Task<Void, Never>?
    private var stage: CursorStage?
    private var model: CursorModel?
    private var modelSetup = ""
    private var lastTurn = Date.distantPast
    private var drawingMonitors: [Any] = []
    private var drawingTimeout: DispatchWorkItem?
    /// Where the user's pointer was when they asked: on the board, "this" means that spot.
    private var askedPointer: CGPoint?
    /// Whether the chat box was open when fn + Control went down (a tap then closes it rather than reopening it).
    private var chatWasOpen = false
    /// The ? button asked for a question: once it's drawn, the chat box opens for the answer.
    private var quizzing = false

    static let followUpWindow: TimeInterval = 180
    private static let minimumHold: TimeInterval = 0.3

    init() {
        recorder.onLevel = { [weak self] level in self?.overlay.model.push(level) }
        voice.onCaption = { [weak self] text in self?.overlay.caption(text) }
        voice.onSpeaking = { [weak self] speaking in
            guard let self, self.phase == .working else { return }
            self.overlay.set(speaking ? .speaking : .thinking)
        }
        overlay.onClose = { [weak self] in self?.closeDrawing() }
        overlay.onReplay = { [weak self] in self?.replayBoard() }
        overlay.onAsk = { [weak self] text in self?.ask(text) }
        overlay.onStep = { [weak self] delta in self?.step(delta) }
        overlay.onQuiz = { [weak self] in self?.quiz() }
        // A finished helper's chip, clicked: Cursor presents what it found (it's in the context with the request).
        CursorCrew.shared.onPresent = { [weak self] member in
            self?.ask("Show me what the helper on \"\(member.title)\" found.", look: false)
        }
    }

    var isListening: Bool { phase == .listening }

    // MARK: Keys

    /// fn + Control went down.
    func keyDown() {
        if phase != .idle { interrupt() } // talking over Cursor stops it and listens again
        // A tap while the chat box is open closes it; holding to talk takes over from it.
        chatWasOpen = overlay.isChatOpen
        overlay.closeChat()
        guard settings.effectiveCursorProvider != nil else {
            notice("Add an API key")
            onNeedsSettings?()
            return
        }
        switch Permissions.microphone {
        case .authorized: break
        case .notDetermined:
            Permissions.requestMicrophone { _ in }
            notice("Allow the microphone")
            return
        default:
            notice("Allow the microphone")
            onNeedsSettings?()
            return
        }
        guard CursorScreen.hasPermission else {
            _ = CursorScreen.requestPermission()
            notice("Allow screen recording")
            onNeedsSettings?()
            return
        }

        endDrawingWatch()
        startTurn()
        let display = CursorDisplay.underPointer()
        self.display = display
        voice.stop()
        overlay.summon(on: display, near: CursorHands.pointer, status: .listening)

        let live = Pipeline.makeLiveTranscriber(config: PipelineConfig.current())
        live.start()
        self.live = live
        recorder.onChunk = { [weak live] chunk in live?.append(chunk) }
        do {
            try recorder.start(deviceUID: settings.inputDeviceUID)
        } catch {
            live.cancel()
            self.live = nil
            Log.error("Cursor: microphone failed to start: \(error.localizedDescription)")
            notice("Microphone unavailable")
            return
        }
        // Open the connection while the user is still talking.
        HTTP.preconnect(settings.effectiveCursorProvider == .openai ? OpenAI.host : Anthropic.host)
        pressStart = Date()
        phase = .listening
    }

    /// fn went up after fn + Control.
    func keyUp() {
        guard phase == .listening else { return }
        let samples = recorder.stop()
        guard let live else { phase = .idle; return }
        self.live = nil
        guard Date().timeIntervalSince(pressStart) >= Self.minimumHold else {
            // A tap: type instead of talking.
            live.cancel()
            phase = .idle
            leave()
            if settings.cursorChatBox, !chatWasOpen, let display { overlay.openChat(on: display) }
            return
        }
        guard AudioAnalysis.containsSpeech(samples) else {
            live.cancel()
            phase = .idle
            notice("Didn't catch that")
            return
        }
        phase = .thinking
        overlay.set(.thinking)
        session += 1
        let id = session
        let display = self.display ?? CursorDisplay.underPointer()
        task = Task { await self.respond(live: live, display: display, id: id) }
    }

    /// Another key while fn + Control are held: probably a shortcut, not a question.
    func otherKeyWhileHeld() {
        guard phase == .listening, Date().timeIntervalSince(pressStart) < 1.5 else { return }
        _ = recorder.stop()
        live?.cancel()
        live = nil
        phase = .idle
        leave()
    }

    /// Esc stops Cursor, or closes its drawing when it's done. Returns true when it did either (so the key is swallowed).
    func escape() -> Bool {
        if overlay.isChatFocused {
            overlay.closeChat()
            return true
        }
        switch phase {
        case .idle:
            guard overlay.hasDrawings else { return false }
            closeDrawing()
        case .listening:
            interrupt()
            overlay.dismiss()
        case .thinking, .working:
            interrupt()
            overlay.closeBoard()
            overlay.dismiss()
        }
        return true
    }

    /// The board's close button (and Esc): stops anything Cursor was still doing with it and takes the drawing away.
    func closeDrawing() {
        if phase == .thinking || phase == .working {
            interrupt()
            overlay.dismiss()
        }
        endDrawingWatch()
        overlay.closeBoard()
    }

    /// The board's replay button: draws it again from the start, narrated.
    func replayBoard() {
        let steps = overlay.allSteps
        guard !steps.isEmpty else { return }
        demo(steps: steps, replay: true)
    }

    /// ‹ and › on the board (and ← → once it's been clicked): back a step at once, or on to the next one, narrated.
    func step(_ delta: Int) {
        if delta < 0 {
            guard overlay.canStepBack else { return }
            if phase != .idle {
                interrupt()
                overlay.dismiss()
            }
            endDrawingWatch()
            overlay.stepBack()
        } else {
            guard phase == .idle, let next = overlay.nextLessonStep else { return }
            play([next], mode: .extend)
        }
    }

    /// The board's ? button: Cursor asks one question about the drawing, then waits for your answer.
    func quiz() {
        guard overlay.hasBoard else { return }
        ask(CursorPrompt.quizMe, look: false)
        quizzing = phase != .idle
    }

    /// A drawing saved earlier, shown again from the dashboard.
    func showSaved(_ record: URL) {
        guard let drawing = CursorLibrary.list().first(where: { $0.record.standardizedFileURL == record.standardizedFileURL }) else { return }
        let steps = CursorLibrary.steps(of: drawing)
        guard !steps.isEmpty else { return }
        model = nil // this conversation never saw it; the board's description tells the next one what's there
        demo(steps: steps, replay: true)
    }

    /// A new question: an old conversation is forgotten, unless the board it drew is still up to talk about.
    private func startTurn() {
        quizzing = false
        overlay.endStepping()
        overlay.beginTurn()
        if Date().timeIntervalSince(lastTurn) > Self.followUpWindow {
            if !overlay.hasBoard { model = nil }
            overlay.clearMarkup()
        }
        askedPointer = CursorHands.pointer
    }

    /// Asks Cursor something typed rather than spoken (the dashboard's test field, or `--cursor "…"`). Without `look`
    /// it doesn't look at the screen (the board's ? button: the question is about the drawing).
    func ask(_ text: String, look: Bool = true) {
        guard !text.trimmed.isEmpty else { return }
        if phase != .idle { interrupt() }
        guard settings.effectiveCursorProvider != nil else {
            notice("Add an API key")
            onNeedsSettings?()
            return
        }
        endDrawingWatch()
        startTurn()
        let display = CursorDisplay.underPointer()
        self.display = display
        overlay.summon(on: display, near: CursorHands.pointer, status: .thinking)
        phase = .thinking
        session += 1
        let id = session
        task = Task {
            let shot = look && CursorScreen.hasPermission ? try? await CursorScreen.capture(display) : nil
            var focus = CursorFocus.current()
            if !look { focus.selection = nil }
            await self.converse(text: text.trimmed, screenshot: shot, display: display, focus: focus, id: id)
        }
    }

    // MARK: Answering

    private func respond(live: LiveTranscriber, display: CursorDisplay, id: Int) async {
        let focus = CursorFocus.current()
        // Finish the transcript and look at the screen at the same time.
        async let heard = live.finish(timeout: 4)
        async let shot = CursorScreen.capture(display)
        let text = ((try? await heard) ?? "").trimmed
        let screenshot = try? await shot
        guard id == session, !Task.isCancelled else { return }
        guard !text.isEmpty else {
            phase = .idle
            notice("Didn't catch that")
            return
        }
        await converse(text: text, screenshot: screenshot, display: display, focus: focus, id: id)
    }

    private func converse(text: String, screenshot: CursorScreenshot?, display: CursorDisplay, focus: CursorFocus, id: Int) async {
        phase = .working
        let canAct = settings.cursorCanAct && !Self.actingDisabled
        let model = conversation(canAct: canAct)
        let stage = CursorStage(display: screenshot?.display ?? display, overlay: overlay, voice: voice, canAct: canAct)
        stage.focus = focus
        self.stage = stage
        voice.begin()
        let onEvent: (CursorEvent) -> Void = { [weak stage] event in
            switch event {
            case .text(let delta): stage?.hold(delta)
            case .call(let call): stage?.enqueue(call)
            case .drawStep(let id, let index, let step): stage?.enqueueStep(callID: id, index: index, step: step)
            }
        }
        var message = "The user said: \"\(text)\"\n\n" + CursorPrompt.context(screenshot: screenshot, focus: focus, canAct: canAct)
        if let board = overlay.boardSummary(pointer: askedPointer) { message += "\n\n" + board }
        if let screen = overlay.screenSummary() { message += "\n\n" + screen }
        if let crew = CursorCrew.shared.summary() { message += "\n\n" + crew }
        do {
            var stop = try await model.send(user: message, screenshot: screenshot, onEvent: onEvent)
            var steps = 0
            var nudged = false
            while true {
                let prose = stage.takeHeld()
                if stop == .done, !stage.drew, !nudged, Self.words(in: prose) >= 25 {
                    // It explained in prose. Ask for the picture instead; the prose is never shown or spoken.
                    nudged = true
                    Log.info("Cursor: asked for a drawing instead of \(Self.words(in: prose)) words")
                    guard id == session, !Task.isCancelled else { return }
                    stop = try await model.send(user: CursorPrompt.drawInstead, screenshot: nil, onEvent: onEvent)
                    continue
                }
                if !stage.drew, !prose.trimmed.isEmpty { stage.say(CursorStage.brief(prose)) }
                guard stop == .toolUse, steps < CursorTools.maxSteps else { break }
                steps += 1
                let results = await stage.collect()
                guard id == session, !Task.isCancelled else { return }
                stop = try await model.send(results: results, onEvent: onEvent)
            }
            switch stop {
            case .toolUse: stage.say(" I'll stop there; that was a lot of steps. Ask me to keep going if you want.")
            case .refusal:
                self.model = nil
                stage.say(" I can't help with that one.")
            case .cutOff: stage.say(" That's as much as I can say in one go.")
            case .done: break
            }
            await stage.finish()
            guard id == session else { return }
            lastTurn = Date()
            wrapUp(stage)
        } catch {
            guard id == session, !Task.isCancelled, !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return }
            Log.error("Cursor failed: \(error.localizedDescription)")
            stage.cancel()
            await fail(Self.friendly(error))
        }
    }

    /// The conversation to continue, or a new one if it's gone quiet, grown long, or the setup changed.
    private func conversation(canAct: Bool) -> CursorModel {
        let provider = settings.effectiveCursorProvider ?? .anthropic
        let speaks = settings.cursorSpeaks
        func orDefault(_ value: String, _ fallback: String) -> String { value.trimmed.isEmpty ? fallback : value.trimmed }
        let name = provider == .openai ? orDefault(settings.cursorOpenAIModel, "gpt-6.2-sol") : orDefault(settings.cursorAnthropicModel, "claude-opus-5-5")
        let setup = "\(provider.rawValue)|\(name)|\(settings.cursorEffort.rawValue)|\(settings.cursorFastMode)|\(canAct)|\(speaks)"
        let recent = Date().timeIntervalSince(lastTurn) < Self.followUpWindow || overlay.hasBoard
        if let model, setup == modelSetup, recent, model.imageCount < 30 {
            return model
        }
        let fresh: CursorModel = provider == .openai
            ? CursorOpenAI(apiKey: settings.openAIKey, model: name, effort: settings.cursorEffort, canAct: canAct, speaks: speaks)
            : CursorClaude(apiKey: settings.anthropicKey, model: name, effort: settings.cursorEffort, fast: settings.cursorFastMode,
                         canAct: canAct, speaks: speaks)
        model = fresh
        modelSetup = setup
        return fresh
    }

    private func wrapUp(_ stage: CursorStage) {
        // If Cursor had to move your pointer and you haven't touched it since, put it back where you left it.
        if let user = stage.userPointer, let left = stage.pointerWeLeft {
            let now = CursorHands.pointer
            if hypot(now.x - left.x, now.y - left.y) < 3 { CursorHands.move(to: user) }
        }
        self.stage = nil
        phase = .idle
        overlay.dismiss(after: voice.lingerTime)
        if overlay.hasMarkup { watchDrawings() }
        if quizzing {
            quizzing = false
            if settings.cursorChatBox, overlay.hasBoard, let display { overlay.openChat(on: display, placeholder: "Your answer") }
        }
    }

    private static func words(in text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).count
    }

    private func fail(_ message: String) async {
        voice.begin()
        overlay.set(.note("Problem"))
        voice.line(message)
        await voice.idle()
        phase = .idle
        overlay.dismiss(after: voice.lingerTime + 0.6)
    }

    private func interrupt() {
        quizzing = false
        session += 1
        task?.cancel()
        task = nil
        stage?.cancel()
        stage = nil
        voice.stop()
        if recorder.isRecording { _ = recorder.stop() }
        live?.cancel()
        live = nil
        overlay.target(nil)
        phase = .idle
    }

    /// Takes Cursor away quietly (nothing happened).
    private func leave() {
        overlay.dismiss()
        if overlay.hasMarkup { watchDrawings() }
    }

    /// A short message in Cursor's label, then gone.
    private func notice(_ text: String) {
        let display = self.display ?? CursorDisplay.underPointer()
        overlay.summon(on: display, near: CursorHands.pointer, status: .note(text))
        overlay.dismiss(after: 1.8)
    }

    // MARK: Drawings left on screen

    /// Marks drawn over the screen stay up for reading after Cursor leaves, until you click or type (or 25 seconds
    /// pass). The board isn't affected: it stays until you close it.
    private func watchDrawings() {
        endDrawingWatch()
        let clear: () -> Void = { [weak self] in
            self?.overlay.clearMarkup()
            self?.endDrawingWatch()
        }
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown], handler: { event in
            guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != CursorHands.marker else { return }
            DispatchQueue.main.async { clear() }
        }) {
            drawingMonitors.append(monitor)
        }
        let timeout = DispatchWorkItem { clear() }
        drawingTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: timeout)
    }

    private func endDrawingWatch() {
        drawingMonitors.forEach { NSEvent.removeMonitor($0) }
        drawingMonitors = []
        drawingTimeout?.cancel()
        drawingTimeout = nil
    }

    // MARK: Errors

    static func friendly(_ error: Error) -> String {
        let provider = AppSettings.shared.effectiveCursorProvider == .openai ? "OpenAI" : "Anthropic"
        if let http = error as? HTTPError {
            switch http.status {
            case 401, 403: return "Your \(provider) key was turned down. Check it in Whisper's settings."
            case 429: return "We're being rate limited. Try again in a moment."
            case 500, 502, 503, 504, 529: return "The model is overloaded right now. Try again in a moment."
            default:
                let detail = http.message.components(separatedBy: ": ").dropFirst().joined(separator: ": ")
                return "That request failed. \(detail.isEmpty ? http.message : detail)".prefix(220).description
            }
        }
        if let url = error as? URLError {
            switch url.code {
            case .notConnectedToInternet, .networkConnectionLost: return "You seem to be offline."
            case .timedOut: return "That took too long. Try again."
            default: break
            }
        }
        if error is CursorScreenError { return "I couldn't see your screen. Allow Screen Recording for Whisper in System Settings." }
        return error.localizedDescription.prefix(200).description
    }

    // MARK: Demo (no API calls)

    /// Plays a scripted lesson so you can see Cursor draw and talk without spending anything. With `replay`, the
    /// steps redraw the board from a clean start (it stays up rather than fading out and back).
    func demo(steps custom: [[String: Any]]? = nil, replay: Bool = false) {
        play(custom ?? Self.demoSteps, mode: replay ? .replay : .fresh)
    }

    private enum PlayMode { case fresh, replay, extend }

    /// Plays drawing steps with narration: on a clean screen, over the board from its start, or on top of it.
    private func play(_ steps: [[String: Any]], mode: PlayMode) {
        if phase != .idle { interrupt() }
        endDrawingWatch()
        var lesson = steps
        switch mode {
        case .fresh:
            overlay.endStepping()
            overlay.clearDrawings()
        case .replay:
            overlay.endStepping()
            if !lesson.isEmpty {
                lesson[0]["clear"] = true
                lesson[0]["board"] = true
            }
        case .extend:
            break
        }
        let replay = mode != .fresh
        let display = (mode == .extend ? overlay.display : nil) ?? CursorDisplay.underPointer()
        self.display = display
        overlay.summon(on: display, near: CursorHands.pointer, status: .thinking)
        phase = .working
        session += 1
        let id = session
        let stage = CursorStage(display: display, overlay: overlay, voice: voice, canAct: false)
        self.stage = stage
        voice.begin()
        task = Task {
            try? await Task.sleep(nanoseconds: replay ? 150_000_000 : 500_000_000)
            for (index, step) in lesson.enumerated() {
                guard id == session else { return }
                stage.enqueue(CursorCall(id: "demo-\(index)", name: "draw", input: step, toolset: nil))
            }
            await stage.finish()
            guard id == session else { return }
            if !replay { lastTurn = .distantPast }
            wrapUp(stage)
        }
    }

    /// `Whisper --cursor-preview [steps.json]`: Cursor's overlay alone, playing a drawing lesson with captions and no
    /// sound, then quitting. No hotkeys, no model, nothing clicked; safe to run next to the installed app.
    static func preview(steps: [[String: Any]]?) {
        CursorVoice.silent = ProcessInfo.processInfo.environment["WHISPER_CURSOR_SPEAK"] != "1"
        CursorPanel.capturable = true
        let cursor = CursorController()
        previewInstance = cursor
        cursor.onPhaseChange = { phase in
            guard phase == .idle else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { exit(0) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { cursor.demo(steps: steps) }
    }
    private static var previewInstance: CursorController?
    /// Set by `--cursor-ask`: never click or type, whatever the settings say.
    private static var actingDisabled = false

    /// `Whisper --cursor-ask "question" [--capturable]`: one typed question, end to end, in its own process, then quits.
    /// Clicking and typing are always off here, and nothing Cursor says is printed or logged: the answer is only shown
    /// and spoken on screen. `--capturable` lets screen recordings see Cursor, to check how it drew. A test can keep the
    /// steps it drew (WHISPER_ASK_RECORD=file.json, a lesson --render-cursor-lesson draws again) and keep it quiet
    /// (WHISPER_CURSOR_QUIET=1).
    static func askOnce(_ text: String, capturable: Bool) {
        actingDisabled = true
        CursorPrompt.testRun = true
        CursorPanel.capturable = capturable
        guard AppSettings.shared.effectiveCursorProvider != nil else {
            Log.error("Cursor test: no Anthropic or OpenAI key")
            exit(2)
        }
        if !CursorScreen.hasPermission { Log.error("Cursor test: no Screen Recording permission, so no screenshot") }
        let environment = ProcessInfo.processInfo.environment
        if environment["WHISPER_CURSOR_QUIET"] == "1" { CursorVoice.silent = true }
        let cursor = CursorController()
        previewInstance = cursor
        let record = environment["WHISPER_ASK_RECORD"]
        if record != nil { cursor.overlay.recorded = [] }
        func keep() {
            guard let record, let steps = cursor.overlay.recorded,
                  let data = try? JSONSerialization.data(withJSONObject: steps, options: [.prettyPrinted, .sortedKeys]) else { return }
            try? data.write(to: URL(fileURLWithPath: record))
        }
        var started = false
        cursor.onPhaseChange = { phase in
            guard phase == .idle else { started = true; return }
            guard started else { return }
            Log.info("Cursor test: finished")
            keep()
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { exit(0) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 240) {
            Log.error("Cursor test: gave up after 4 minutes")
            keep()
            exit(3)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { cursor.ask(text) }
    }

    static let demoSteps: [[String: Any]] = [
        ["board": true, "title": "Pythagorean theorem", "say": "A right triangle: short sides a and b, long side c.",
         "shapes": [
            ["type": "polygon", "points": [[360, 400], [540, 400], [360, 265]], "fill": "light", "id": "triangle"],
            ["type": "angle", "points": [[540, 400], [360, 400], [360, 265]], "right": true],
            ["type": "text", "text": "a", "at": [450, 383]],
            ["type": "text", "text": "b", "at": [377, 334]],
            ["type": "text", "text": "c", "at": [428, 345]],
         ]],
        ["board": true, "say": "A square on each short side: a squared, b squared.",
         "shapes": [
            ["type": "polygon", "points": [[360, 400], [540, 400], [540, 580], [360, 580]], "fill": "hatch"],
            ["type": "text", "text": "a²", "at": [450, 490], "size": "large"],
            ["type": "polygon", "points": [[360, 265], [360, 400], [225, 400], [225, 265]], "fill": "hatch"],
            ["type": "text", "text": "b²", "at": [292, 332], "size": "large"],
         ]],
        ["board": true, "say": "And one on the long side: c squared.",
         "shapes": [
            ["type": "polygon", "points": [[360, 265], [540, 400], [675, 220], [495, 85]], "fill": "light"],
            ["type": "text", "text": "c²", "at": [517, 242], "size": "large"],
         ]],
        ["board": true, "say": "The small squares exactly fill the big one.",
         "shapes": [
            ["type": "text", "text": "a² + b² = c²", "at": [830, 420], "size": "title"],
            ["type": "curve", "points": [[815, 380], [730, 330], [592, 302]], "arrow": "end", "dashed": true],
         ]],
    ]
}
