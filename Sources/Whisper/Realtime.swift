import Foundation

/// Streams microphone audio to OpenAI's Realtime transcription API while the user is still talking.
///
/// Audio is committed in segments at natural pauses, and each segment is transcribed as soon as it's
/// committed. When fn is released only the last few seconds are still pending, so the transcript is
/// ready almost immediately instead of after a full upload and transcription.
final class RealtimeTranscriber: NSObject, URLSessionWebSocketDelegate, LiveTranscriber {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let sampleRate = 24_000
    private static let packetSamples = 2_400                    // 100 ms per append message
    private static let speechRMS: Float = 0.006                 // louder than this counts as speech
    private static let pauseToCommit = sampleRate * 55 / 100    // commit after 0.55 s of silence…
    private static let minimumSegment = sampleRate * 3 / 2      // …once the segment has 1.5 s of audio
    private static let maximumSegment = sampleRate * 90         // never let one segment grow past 90 s
    private static let minimumCommit = sampleRate / 10          // the API rejects commits under 100 ms

    private let apiKey: String
    private let model: String
    private let languages: [String]
    private let prompt: String
    private let keywords: [String]
    private let queue = DispatchQueue(label: "whisper.realtime")
    private var urlSession: URLSession?
    private var socket: URLSessionWebSocketTask?

    // Everything below is only touched on `queue`.
    private var ready = false
    private var updateAttempts = 0
    private var outbox: [String] = []
    private var packet: [Int16] = []
    private var segmentSamples = 0
    private var segmentHasSpeech = false
    private var silentSamples = 0
    private var commitsSent = 0
    private var committedOrder: [String] = []
    private var transcripts: [String: String] = [:]
    private var finishing = false
    private var failure: String?
    private var closed = false
    private var continuation: CheckedContinuation<String, Error>?
    private var emitted = 0

    var onSegment: ((String) -> Void)?
    var onPause: ((String) -> Void)? // unused: OpenAI's stream already finishes a piece at each pause

    init(apiKey: String, model: String, languages: [String], prompt: String, keywords: [String]) {
        self.apiKey = apiKey
        self.model = model
        self.languages = languages
        self.prompt = prompt
        self.keywords = keywords
    }

    /// Number of segments committed so far.
    var segmentCount: Int { queue.sync { commitsSent } }

    // MARK: Lifecycle

    func start() {
        guard let url = URL(string: "wss://api.openai.com/v1/realtime?intent=transcription") else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 8 << 20
        urlSession = session
        socket = task
        task.resume()
        receive()
        queue.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, !self.ready, !self.closed else { return }
            self.fail("Couldn't start streaming transcription in time")
        }
    }

    /// Adds microphone samples (24 kHz mono). Safe to call from the audio thread.
    func append(_ samples: [Float]) {
        queue.async { [weak self] in
            guard let self, !self.closed, !self.finishing else { return }
            for sample in samples {
                self.packet.append(Int16(max(-1, min(1, sample)) * Float(Int16.max)))
            }
            while self.packet.count >= Self.packetSamples {
                let chunk = Array(self.packet.prefix(Self.packetSamples))
                self.packet.removeFirst(Self.packetSamples)
                self.emit(chunk)
            }
        }
    }

    /// Sends the rest of the audio and waits for every segment's transcript.
    func finish(timeout: TimeInterval) async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            queue.async { [self] in
                if let failure { continuation.resume(throwing: Failure(message: failure)); return }
                if closed { continuation.resume(throwing: CancellationError()); return }
                self.continuation = continuation
                if !packet.isEmpty {
                    emit(packet)
                    packet = []
                }
                finishing = true
                if segmentSamples > 0, segmentHasSpeech || commitsSent == 0 {
                    if segmentSamples < Self.minimumCommit {
                        emit([Int16](repeating: 0, count: Self.minimumCommit - segmentSamples))
                    }
                    commit()
                } else if segmentSamples > 0 {
                    enqueue(["type": "input_audio_buffer.clear"]) // trailing silence: nothing to transcribe
                    segmentSamples = 0
                }
                checkDone()
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    guard let self, self.continuation != nil else { return }
                    self.fail("Streaming transcription timed out")
                }
            }
        }
    }

    func cancel() {
        queue.async { [weak self] in
            guard let self else { return }
            if let continuation = self.continuation {
                self.continuation = nil
                continuation.resume(throwing: CancellationError())
            }
            self.close()
        }
    }

    // MARK: Audio segmentation (on queue)

    private func emit(_ pcm: [Int16]) {
        let bytes = pcm.withUnsafeBufferPointer { Data(buffer: $0) }
        enqueue(["type": "input_audio_buffer.append", "audio": bytes.base64EncodedString()])

        var sum: Float = 0
        for value in pcm {
            let sample = Float(value) / Float(Int16.max)
            sum += sample * sample
        }
        let rms = pcm.isEmpty ? 0 : (sum / Float(pcm.count)).squareRoot()
        segmentSamples += pcm.count
        if rms > Self.speechRMS {
            segmentHasSpeech = true
            silentSamples = 0
        } else {
            silentSamples += pcm.count
        }
        guard !finishing else { return }
        let pausedAfterSpeech = segmentHasSpeech && silentSamples >= Self.pauseToCommit && segmentSamples >= Self.minimumSegment
        if pausedAfterSpeech || segmentSamples >= Self.maximumSegment { commit() }
    }

    private func commit() {
        enqueue(["type": "input_audio_buffer.commit"])
        commitsSent += 1
        segmentSamples = 0
        segmentHasSpeech = false
        silentSamples = 0
    }

    private func enqueue(_ event: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: event),
              let text = String(data: data, encoding: .utf8) else { return }
        if ready { send(text) } else { outbox.append(text) }
    }

    /// Hands finished segments to `onSegment` in the order they were spoken.
    private func emitReady() {
        while emitted < committedOrder.count, let text = transcripts[committedOrder[emitted]] {
            emitted += 1
            let piece = text.trimmed
            if !piece.isEmpty { onSegment?(piece) }
        }
    }

    private func checkDone() {
        guard finishing, let continuation, committedOrder.count >= commitsSent,
              committedOrder.allSatisfy({ transcripts[$0] != nil }) else { return }
        self.continuation = nil
        let text = TranscriptJoin.join(committedOrder.compactMap { transcripts[$0] })
        continuation.resume(returning: text)
        close()
    }

    // MARK: Protocol (on queue)

    private func sessionUpdate(minimal: Bool) -> [String: Any] {
        var transcription: [String: Any] = ["model": model]
        if !minimal {
            if !prompt.isEmpty { transcription["prompt"] = String(prompt.prefix(600)) }
            let forbidden = CharacterSet(charactersIn: "<>\r\n")
            let terms = keywords.prefix(100)
                .map { $0.components(separatedBy: forbidden).joined().trimmed }
                .filter { !$0.isEmpty }
            if !terms.isEmpty { transcription["keywords"] = terms }
            if !languages.isEmpty { transcription["languages"] = languages }
        }
        let input: [String: Any] = [
            "format": ["type": "audio/pcm", "rate": Self.sampleRate],
            "transcription": transcription,
            "turn_detection": NSNull(), // we decide where segments end
        ]
        return ["type": "session.update", "session": ["type": "transcription", "audio": ["input": input]]]
    }

    private func sendSessionUpdate() {
        updateAttempts += 1
        guard let data = try? JSONSerialization.data(withJSONObject: sessionUpdate(minimal: updateAttempts > 1)),
              let text = String(data: data, encoding: .utf8) else { return }
        send(text)
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = event["type"] as? String else { return }
        switch type {
        case "session.created":
            sendSessionUpdate()
        case "session.updated":
            guard !ready else { return }
            ready = true
            let pending = outbox
            outbox = []
            pending.forEach(send)
        case "input_audio_buffer.committed":
            if let id = event["item_id"] as? String, !committedOrder.contains(id) { committedOrder.append(id) }
            emitReady()
            checkDone()
        case "conversation.item.input_audio_transcription.completed":
            if let id = event["item_id"] as? String { transcripts[id] = event["transcript"] as? String ?? "" }
            emitReady()
            checkDone()
        case "conversation.item.input_audio_transcription.failed":
            let error = event["error"] as? [String: Any]
            fail("Streaming transcription failed: \(error?["message"] as? String ?? "unknown error")")
        case "error":
            let error = event["error"] as? [String: Any] ?? [:]
            let message = error["message"] as? String ?? "unknown error"
            let code = error["code"] as? String ?? ""
            if !ready && updateAttempts == 1 {
                Log.error("Streaming setup rejected (\(message)); retrying with basic settings")
                sendSessionUpdate()
            } else if code.contains("commit_empty") || message.lowercased().contains("buffer too small") {
                commitsSent = max(0, commitsSent - 1) // that segment had no audio after all
                checkDone()
            } else {
                fail("OpenAI streaming error: \(message)")
            }
        default:
            break
        }
    }

    private func send(_ text: String) {
        socket?.send(.string(text)) { [weak self] error in
            guard let error else { return }
            self?.queue.async { self?.fail("Streaming connection error: \(error.localizedDescription)") }
        }
    }

    private func receive() {
        socket?.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard !self.closed else { return }
                switch result {
                case .success(.string(let text)):
                    self.handle(text)
                    self.receive()
                case .success:
                    self.receive()
                case .failure(let error):
                    self.fail(self.connectionMessage(error))
                }
            }
        }
    }

    private func connectionMessage(_ error: Error) -> String {
        if let response = socket?.response as? HTTPURLResponse, !(200..<300).contains(response.statusCode),
           response.statusCode != 101 {
            return "OpenAI streaming error \(response.statusCode)"
        }
        return "Streaming connection error: \(error.localizedDescription)"
    }

    private func fail(_ message: String) {
        guard failure == nil, !closed else { return }
        failure = message
        if let continuation {
            self.continuation = nil
            continuation.resume(throwing: Failure(message: message))
        }
        close()
    }

    private func close() {
        guard !closed else { return }
        closed = true
        socket?.cancel(with: .normalClosure, reason: nil)
        urlSession?.invalidateAndCancel()
        socket = nil
        urlSession = nil
    }

    // MARK: URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            let detail = reason.flatMap { String(data: $0, encoding: .utf8) } ?? "code \(closeCode.rawValue)"
            self.fail("Streaming connection closed (\(detail))")
        }
    }
}
