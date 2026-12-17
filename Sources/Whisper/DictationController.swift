import Cocoa

/// The dictation state machine: fn down → record → fn up → transcribe → clean up → paste.
final class DictationController {
    enum State { case idle, recording, processing }

    private(set) var state: State = .idle { didSet { onStateChange?(state) } }
    var onStateChange: ((State) -> Void)?
    var onNeedsSettings: (() -> Void)?

    private let recorder = AudioRecorder()
    private let overlay: OverlayController
    private let settings = AppSettings.shared
    private var session = 0               // bumps on every start/cancel so stale work is ignored
    private var handsFree = false
    private var recordStart = Date.distantPast
    private var lastShortTapEnd = Date.distantPast
    private var context = DictationContext()
    private var processingTask: Task<Void, Never>?
    private var maxDurationWork: DispatchWorkItem?
    private var streamer: LiveTranscriber?
    private var cleaner: LiveCleaner?
    private var releaseTime = Date.distantPast
    private var silenceAtRelease: TimeInterval = 0

    private static let maxRecordingSeconds: TimeInterval = 600
    private static let minimumHold: TimeInterval = 0.3
    private static let doubleTapWindow: TimeInterval = 0.4

    init(overlay: OverlayController) {
        self.overlay = overlay
        recorder.onLevel = { [weak overlay] level in overlay?.model.push(level) }
    }

    // MARK: Key events

    func fnDown() {
        switch state {
        case .idle:
            let isDoubleTap = Date().timeIntervalSince(lastShortTapEnd) < Self.doubleTapWindow
            startRecording(handsFree: isDoubleTap)
        case .recording:
            if handsFree { finishRecording() }
        case .processing:
            break
        }
    }

    func fnUp() {
        guard state == .recording, !handsFree else { return }
        if Date().timeIntervalSince(recordStart) < Self.minimumHold {
            lastShortTapEnd = Date() // a quick tap: maybe the first half of a double-tap
            cancelRecording(signal: nil)
            return
        }
        finishRecording()
    }

    /// TALK on the pill: starts hands-free dictation.
    func talkFromPill() {
        guard state == .idle else { return }
        startRecording(handsFree: true)
    }

    /// STOP on the pill: finishes a hands-free dictation.
    func stopFromPill() {
        guard state == .recording else { return }
        finishRecording()
    }

    /// fn + Space switches to hands-free. Returns true to swallow the Space keystroke.
    func spaceWhileFnHeld() -> Bool {
        guard state == .recording else { return false }
        if !handsFree {
            handsFree = true
            overlay.show(.handsFree)
        }
        return true
    }

    /// fn + another key right away is probably a shortcut (fn+F1, fn+←), not dictation.
    func otherKeyWhileFnHeld() {
        guard state == .recording, !handsFree else { return }
        if Date().timeIntervalSince(recordStart) < 1.5 { cancelRecording(signal: nil) }
    }

    /// fn + Control: Cursor takes over. A dictation that just started with fn is dropped silently; a hands-free
    /// one is finished and typed as usual first.
    func abandonForCursor() {
        guard state == .recording else { return }
        if handsFree { finishRecording() } else { cancelRecording(signal: nil) }
    }

    /// Returns true when Esc cancelled something (and should be swallowed).
    func escapePressed() -> Bool {
        switch state {
        case .idle:
            return false
        case .recording:
            cancelRecording(signal: .cancelled)
            return true
        case .processing:
            session += 1
            if recorder.isRecording { _ = recorder.stop() }
            stopStreaming()
            processingTask?.cancel()
            processingTask = nil
            state = .idle
            overlay.flash(.error(.cancelled))
            return true
        }
    }

    // MARK: Recording

    private func startRecording(handsFree startHandsFree: Bool) {
        guard preflight() else { return }
        session += 1
        let id = session
        context = DictationContext()
        // Start the speech engine first so no audio is missed (it buffers until it's ready), and clean up
        // each finished sentence in the background while the user keeps talking.
        let config = PipelineConfig.current()
        let live = Pipeline.makeLiveTranscriber(config: config)
        let liveCleaner = LiveCleaner(config: config, context: DictationContext())
        live.onSegment = { [weak liveCleaner] segment in liveCleaner?.add(segment: segment) }
        live.onPause = { [weak liveCleaner] soFar in liveCleaner?.speculate(soFar: soFar) }
        live.start()
        streamer = live
        cleaner = liveCleaner
        recorder.onChunk = { [weak live] chunk in live?.append(chunk) }
        do {
            try recorder.start(deviceUID: settings.inputDeviceUID)
        } catch {
            stopStreaming()
            Log.error("Microphone failed to start: \(error.localizedDescription)")
            overlay.flash(.error(.noMic))
            return
        }
        handsFree = startHandsFree
        recordStart = Date()
        state = .recording
        overlay.model.resetLevels()
        overlay.show(handsFree ? .handsFree : .listening)
        if settings.playSounds { Sound.start() }

        // Warm up connections while the user talks.
        switch config.provider {
        case .openai: HTTP.preconnect(OpenAI.host)
        case .groq: HTTP.preconnect(Groq.host)
        case .anthropic: HTTP.preconnect(Anthropic.host)
        default: break
        }

        let includeText = settings.useScreenContext
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let captured = ContextReader.capture(includeText: includeText)
            DispatchQueue.main.async {
                guard let self, self.session == id else { return }
                self.context = captured
                self.cleaner?.updateContext(captured)
            }
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.session == id, self.state == .recording else { return }
            self.finishRecording()
        }
        maxDurationWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.maxRecordingSeconds, execute: work)
    }

    private func cancelRecording(signal: PillSignal?) {
        session += 1
        maxDurationWork?.cancel()
        _ = recorder.stop()
        stopStreaming()
        handsFree = false
        state = .idle
        if let signal { overlay.flash(.error(signal)) } else { overlay.rest() }
    }

    private func finishRecording() {
        maxDurationWork?.cancel()
        let id = session
        handsFree = false
        state = .processing
        overlay.show(.processing)
        // Keep recording a moment longer so the last syllable isn't clipped, unless the user already stopped talking.
        releaseTime = Date()
        silenceAtRelease = recorder.trailingSilence
        let tail = silenceAtRelease >= 0.25 ? 0 : 0.15
        DispatchQueue.main.asyncAfter(deadline: .now() + tail) { [weak self] in
            guard let self, self.session == id else { return }
            let samples = self.recorder.stop()
            self.recorder.onChunk = nil
            if self.settings.playSounds { Sound.stop() }
            let context = self.context
            let config = PipelineConfig.current()
            let live = self.streamer
            let liveCleaner = self.cleaner
            self.processingTask = Task { [weak self] in
                await self?.process(samples: samples, live: live, cleaner: liveCleaner, context: context,
                                    config: config, id: id)
            }
        }
    }

    private func stopStreaming() {
        recorder.onChunk = nil
        streamer?.cancel()
        streamer = nil
        cleaner?.cancel()
        cleaner = nil
    }

    // MARK: Processing

    private func process(samples: [Float], live: LiveTranscriber?, cleaner: LiveCleaner?, context: DictationContext,
                         config: PipelineConfig, id: Int) async {
        let seconds = Double(samples.count) / AudioRecorder.sampleRate
        guard seconds >= 0.3, AudioAnalysis.containsSpeech(samples) else {
            live?.cancel()
            cleaner?.cancel()
            await MainActor.run { self.fail(id: id, .noSpeech) }
            return
        }
        do {
            let result = try await Pipeline.run(samples: samples, live: live, cleaner: cleaner, context: context,
                                                config: config)
            await MainActor.run { self.deliver(result, context: context, seconds: seconds, id: id) }
        } catch is CancellationError {
            return // cancelled with Esc
        } catch {
            Log.error("Dictation failed: \(error.localizedDescription)")
            let message = Self.friendly(error)
            await MainActor.run { self.fail(id: id, .word(message)) }
        }
    }

    private func deliver(_ result: PipelineResult, context: DictationContext, seconds: Double, id: Int) {
        guard session == id, state == .processing else { return }
        processingTask = nil
        streamer = nil
        cleaner = nil
        state = .idle
        guard !result.text.isEmpty else {
            overlay.flash(.error(.noSpeech))
            return
        }
        let pasted = Paster.insert(result.text, autoPaste: settings.autoPaste, restoreClipboard: settings.restoreClipboard)
        Log.info(String(format: "Text ready %.2fs after fn was released (speech ended %.2fs before)%@",
                        Date().timeIntervalSince(releaseTime), silenceAtRelease,
                        result.skippedCleanup ? " (instant)" : ""))
        let entry = HistoryEntry(date: Date(), raw: result.raw, text: result.text, app: context.appName,
                                 bundleID: context.bundleID, category: context.category, seconds: seconds)
        HistoryStore.shared.add(entry, persist: settings.saveHistory)
        StatsStore.shared.record(entry)
        if result.cleanupError != nil {
            overlay.flash(.error(.word("Raw text"))) // cleanup failed; the transcript went in as heard
        } else if pasted {
            overlay.rest() // the text appearing is the confirmation
        } else {
            overlay.flash(.success(.copied))
        }
    }

    private func fail(id: Int, _ signal: PillSignal) {
        guard session == id, state == .processing else { return }
        processingTask = nil
        streamer = nil
        cleaner = nil
        state = .idle
        overlay.flash(.error(signal))
    }

    private func preflight() -> Bool {
        if settings.speechEngine == .openai && settings.openAIKey.isEmpty {
            Log.info("No OpenAI key saved; using on-device speech recognition")
        }
        switch Permissions.microphone {
        case .authorized:
            return true
        case .notDetermined:
            overlay.flash(.error(.noMic))
            Permissions.requestMicrophone { _ in }
            return false
        default:
            overlay.flash(.error(.noMic))
            onNeedsSettings?()
            return false
        }
    }

    private static func friendly(_ error: Error) -> String {
        if let http = error as? HTTPError {
            switch http.status {
            case 401: return "Key rejected"
            case 403: return "No model access"
            case 404: return "Unknown model"
            case 429: return "Rate limited"
            case 500...599: return "Service down"
            default: break
            }
        }
        if let url = error as? URLError {
            switch url.code {
            case .notConnectedToInternet, .networkConnectionLost: return "Offline"
            case .timedOut: return "Timed out"
            default: break
            }
        }
        return "Failed" // the log has the details
    }
}
