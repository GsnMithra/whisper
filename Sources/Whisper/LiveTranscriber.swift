import AVFoundation
import Foundation
import Speech

/// A speech engine that transcribes while the user is still talking.
protocol LiveTranscriber: AnyObject {
    /// Called with each finished piece of transcript, in order, while audio is still coming in.
    var onSegment: ((String) -> Void)? { get set }
    /// Called when the user pauses, with the best guess so far of everything said: the finished pieces plus
    /// the piece still being recognized. The final transcript usually turns out the same.
    var onPause: ((String) -> Void)? { get set }
    var segmentCount: Int { get }
    func start()
    /// Microphone samples, 24 kHz mono. Safe to call from the audio thread.
    func append(_ samples: [Float])
    /// Ends the audio and returns the whole transcript (every segment, joined).
    func finish(timeout: TimeInterval) async throws -> String
    func cancel()
}

enum TranscriptJoin {
    static func join(_ pieces: [String]) -> String {
        pieces.map { $0.trimmed }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func normalized(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Just the words, in lowercase: two transcripts that differ only in punctuation or capitals match.
    static func words(_ text: String) -> String {
        text.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "’") })
            .joined(separator: " ")
    }

    /// The live guess sometimes has a stray letter ("by m tomorrow") that the final transcript drops. Cleanup
    /// might turn it into something ("by 8 tomorrow"), so it's removed before cleaning a guess. If the final
    /// transcript does have the letter ("plan B"), the words won't match and the guess's cleanup isn't used.
    static func withoutStrayLetters(_ text: String) -> String {
        normalized(text.replacingOccurrences(of: #"(?i)(?<![\w'’.])[b-hj-z](?![\w'’.])"#, with: "",
                                             options: .regularExpression))
            .replacingOccurrences(of: " ,", with: ",")
    }
}

// MARK: - Apple's on-device speech recognizer (macOS 26 SpeechAnalyzer)

enum SpeechModels {
    private static var preparedLocales: Set<String> = []
    private static let lock = NSLock()

    /// The recognizer locale closest to the user's language, e.g. en_US or en_IN.
    static func locale() async -> Locale {
        await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) ?? Locale(identifier: "en_US")
    }

    /// Downloads the speech model for this locale the first time it's needed (once per launch check).
    static func ensureInstalled(_ transcriber: SpeechTranscriber, locale: Locale) async throws {
        let key = locale.identifier
        guard !lock.withLock({ preparedLocales.contains(key) }) else { return }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            Log.info("Downloading Apple's speech model for \(key)")
            try await request.downloadAndInstall()
        }
        _ = lock.withLock { preparedLocales.insert(key) }
    }

    /// Loads the model at launch so the first dictation starts instantly.
    static func warmUp() {
        Task.detached(priority: .utility) {
            let locale = await locale()
            let transcriber = SpeechTranscriber(locale: locale, preset: AppleSpeechTranscriber.preset)
            do {
                try await ensureInstalled(transcriber, locale: locale)
                if let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) {
                    let analyzer = SpeechAnalyzer(modules: [transcriber])
                    try await analyzer.prepareToAnalyze(in: format)
                    await analyzer.cancelAndFinishNow()
                }
                Log.info("On-device speech model ready (\(locale.identifier))")
            } catch {
                Log.error("On-device speech model unavailable: \(error.localizedDescription)")
            }
        }
    }
}

final class AppleSpeechTranscriber: LiveTranscriber {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    var onSegment: ((String) -> Void)?
    var onPause: ((String) -> Void)?
    var segmentCount: Int { lock.withLock { segments.count } }

    /// Progressive: also reports the piece still being spoken, which `onPause` needs.
    static let preset: SpeechTranscriber.Preset = .progressiveTranscription
    /// After a pause this long while fn is still held, once recognition has caught up with the end of the
    /// speech, cleanup starts on what was heard so far. A short dictation is then usually written by the time
    /// fn is released, as long ones already were. (Asking the recognizer to finalize early instead garbles
    /// whatever is said after it, on macOS 26.)
    private static let pause: TimeInterval = 0.3

    private let vocabulary: [String]
    private let lock = NSLock()
    private let input: AsyncStream<AnalyzerInput>
    private let inputContinuation: AsyncStream<AnalyzerInput>.Continuation
    private let sourceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: AudioRecorder.sampleRate,
                                             channels: 1, interleaved: false)!
    // Guarded by `lock`.
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var pending: [[Float]] = []
    private var segments: [String] = []
    private var inProgress = ""                // the piece still being recognized (volatile result)
    private var activity = SpeechActivity()
    private var audioSeconds: Double = 0       // audio received so far (the recognizer's timeline)
    private var recognizedUntil: Double = 0    // how far into the audio recognition has got
    private var pauseHandled = true            // no speech since the last onPause
    private var pauseScheduled = false
    private var pauseGeneration = 0
    private var ended = false

    private var setupTask: Task<(SpeechAnalyzer, Task<Void, Error>), Error>?

    init(vocabulary: [String]) {
        self.vocabulary = vocabulary
        (input, inputContinuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
    }

    func start() {
        let vocabulary = self.vocabulary
        setupTask = Task { [weak self] in
            let locale = await SpeechModels.locale()
            let transcriber = SpeechTranscriber(locale: locale, preset: AppleSpeechTranscriber.preset)
            try await SpeechModels.ensureInstalled(transcriber, locale: locale)
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
                throw Failure(message: "The on-device speech model has no usable audio format")
            }
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            if !vocabulary.isEmpty {
                let context = AnalysisContext()
                context.contextualStrings[.general] = Array(vocabulary.prefix(100))
                try? await analyzer.setContext(context)
            }
            let collector = Task { [weak self] in
                for try await result in transcriber.results {
                    let text = String(result.text.characters), end = result.range.end.seconds
                    if result.isFinal {
                        self?.received(text, through: end)
                    } else {
                        self?.receivedInProgress(text, through: end)
                    }
                }
            }
            guard let self else { throw CancellationError() }
            self.setFormat(format)
            try await analyzer.start(inputSequence: self.input)
            return (analyzer, collector)
        }
    }

    func append(_ samples: [Float]) {
        lock.lock()
        defer { lock.unlock() }
        guard !ended else { return }
        if converter == nil {
            pending.append(samples)
        } else {
            convertAndSend(samples)
        }
        audioSeconds += Double(samples.count) / AudioRecorder.sampleRate
        if activity.feed(samples) {
            pauseHandled = false
            pauseScheduled = false
            pauseGeneration += 1 // still talking: forget any pause about to be reported
        }
        checkPause(guessChanged: false)
    }

    func finish(timeout: TimeInterval) async throws -> String {
        lock.withLock { ended = true }
        guard let setupTask else { throw Failure(message: "On-device recognition never started") }
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { [self] in
                let (analyzer, collector) = try await setupTask.value
                inputContinuation.finish()
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                try await collector.value
                return lock.withLock { TranscriptJoin.join(segments) }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw Failure(message: "On-device recognition timed out")
            }
            defer { group.cancelAll() }
            guard let text = try await group.next() else { throw Failure(message: "On-device recognition failed") }
            return text
        }
    }

    func cancel() {
        lock.withLock { ended = true }
        inputContinuation.finish()
        let task = setupTask
        Task {
            if let (analyzer, collector) = try? await task?.value {
                await analyzer.cancelAndFinishNow()
                collector.cancel()
            }
        }
        setupTask?.cancel()
    }

    // MARK: Private

    private func received(_ text: String, through end: Double) {
        let piece = text.trimmed
        lock.withLock {
            inProgress = ""
            if !piece.isEmpty { segments.append(piece) }
            if end.isFinite { recognizedUntil = max(recognizedUntil, end) }
        }
        if !piece.isEmpty { onSegment?(piece) }
        lock.withLock { checkPause(guessChanged: true) }
    }

    private func receivedInProgress(_ text: String, through end: Double) {
        lock.withLock {
            inProgress = text.trimmed
            if end.isFinite { recognizedUntil = max(recognizedUntil, end) }
            checkPause(guessChanged: true)
        }
    }

    /// Called with `lock` held. Reports a pause once the user has been quiet long enough and recognition has
    /// caught up with the end of their speech. Recognition runs in blocks of about a second and reports each
    /// block's words as a quick burst of updates, so it waits for the burst to settle first.
    private func checkPause(guessChanged: Bool) {
        guard !pauseHandled, !ended, activity.silentSeconds >= Self.pause,
              recognizedUntil >= audioSeconds - activity.silentSeconds - 0.02,
              guessChanged || !pauseScheduled else { return }
        pauseScheduled = true
        pauseGeneration += 1
        let generation = pauseGeneration
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.reportPause(generation)
        }
    }

    private func reportPause(_ generation: Int) {
        let (soFar, handler): (String, ((String) -> Void)?) = lock.withLock {
            guard generation == pauseGeneration, !pauseHandled, !ended else { return ("", nil) }
            pauseHandled = true
            return (TranscriptJoin.join(segments + [inProgress]), onPause)
        }
        guard !soFar.isEmpty, let handler else { return }
        handler(soFar)
    }

    private func setFormat(_ format: AVAudioFormat) {
        lock.lock()
        defer { lock.unlock() }
        targetFormat = format
        converter = AVAudioConverter(from: sourceFormat, to: format)
        let buffered = pending
        pending = []
        for samples in buffered { convertAndSend(samples) }
        // Audio that arrived after fn was released but before setup finished has now been sent.
    }

    /// Called with `lock` held.
    private func convertAndSend(_ samples: [Float]) {
        guard let converter, let targetFormat, !samples.isEmpty,
              let source = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }
        source.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { pointer in
            source.floatChannelData?[0].update(from: pointer.baseAddress!, count: samples.count)
        }
        let ratio = targetFormat.sampleRate / sourceFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(samples.count) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return source
        }
        guard status != .error, output.frameLength > 0 else { return }
        inputContinuation.yield(AnalyzerInput(buffer: output))
    }
}
