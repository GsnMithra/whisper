import AVFoundation
import Foundation

/// Cursor's voice. Replies are spoken sentence by sentence while they're still streaming in, on this Mac or with
/// an OpenAI voice, and the caption follows whatever is being said. With speech off, the caption streams the
/// reply live, word by word, and stays up long enough to read.
@MainActor
final class CursorVoice: NSObject {
    var onCaption: ((String?) -> Void)?
    var onSpeaking: ((Bool) -> Void)?

    private let synthesizer = AVSpeechSynthesizer()
    private var spoken = true
    private var engine = CursorVoiceEngine.onDevice
    private var voice: AVSpeechSynthesisVoice?
    private var buffer = ""
    private var live = ""
    private var readUntil = Date.distantPast
    private var pending = 0
    private var active = Set<ObjectIdentifier>()
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var lines: [(text: String, audio: Task<Data?, Never>)] = []
    private var player: AVAudioPlayer?
    private var playing = false

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    var speaksAloud: Bool { spoken }

    /// Starts a new reply: stops anything still playing and picks up the current settings.
    /// `--cursor-preview` only: captions, no sound, whatever the settings say.
    static var silent = false

    func begin() {
        stop()
        let settings = AppSettings.shared
        spoken = settings.cursorSpeaks && !Self.silent
        engine = settings.cursorVoiceEngine == .openai && !settings.openAIKey.isEmpty ? .openai : .onDevice
        voice = Self.voice(identifier: settings.cursorVoice)
        live = ""
        readUntil = .distantPast
    }

    /// Streaming reply text. Spoken a sentence at a time, or captioned as it arrives.
    func say(_ text: String) {
        guard !text.isEmpty else { return }
        if !spoken {
            live += text
            onCaption?(Self.tail(of: Self.clean(live)))
            readUntil = max(readUntil, Date()).addingTimeInterval(Self.readingTime(text, perWordOnly: true))
            return
        }
        buffer += text
        while let sentence = nextSentence() { speak(sentence) }
    }

    /// Speaks whatever is left of the reply.
    func flush() {
        guard spoken else { return }
        let rest = buffer
        buffer = ""
        speak(rest)
    }

    /// A line of its own, like the narration for one drawing step: it starts a fresh caption.
    func line(_ text: String) {
        if spoken {
            flush()
            speak(text)
        } else {
            live = text + " "
            onCaption?(Self.tail(of: Self.clean(text)))
            readUntil = Date().addingTimeInterval(Self.readingTime(text, perWordOnly: false))
        }
    }

    /// Waits until everything queued has been said (or, with speech off, shown long enough to read).
    func idle() async {
        if !spoken {
            let wait = readUntil.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            return
        }
        guard pending > 0 else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// How long the last caption should stay up once everything's done.
    var lingerTime: TimeInterval { spoken ? 1.1 : max(1.2, readUntil.timeIntervalSinceNow + 0.6) }

    func stop() {
        buffer = ""
        lines.forEach { $0.audio.cancel() }
        lines = []
        player?.stop()
        player = nil
        playing = false
        active = []
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        pending = 0
        finishWaiting()
    }

    // MARK: Speaking

    private func speak(_ raw: String) {
        let text = Self.clean(raw)
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return }
        pending += 1
        if pending == 1 { onSpeaking?(true) }
        switch engine {
        case .onDevice:
            speakOnDevice(text)
        case .openai:
            lines.append((text, Task { await Self.fetchSpeech(text) }))
            pump()
        }
    }

    private func speakOnDevice(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.06
        utterance.prefersAssistiveTechnologySettings = false
        active.insert(ObjectIdentifier(utterance))
        synthesizer.speak(utterance)
    }

    /// Plays OpenAI lines in order. Each one was requested as soon as its sentence was ready, so the next is
    /// usually waiting by the time the current one ends.
    private func pump() {
        guard !playing, !lines.isEmpty else { return }
        let line = lines.removeFirst()
        playing = true
        Task { @MainActor in
            let data = await line.audio.value
            guard self.playing else { return }
            if let data, let player = try? AVAudioPlayer(data: data) {
                self.player = player
                player.delegate = self
                self.onCaption?(line.text)
                if player.play() { return }
            }
            // No audio (offline, key problem): say it on this Mac instead.
            self.playing = false
            self.speakOnDevice(line.text)
            self.pump()
        }
    }

    private func lineDone() {
        guard pending > 0 else { return }
        pending -= 1
        if pending == 0 {
            onSpeaking?(false)
            finishWaiting()
        }
    }

    private func finishWaiting() {
        let waiting = waiters
        waiters = []
        waiting.forEach { $0.resume() }
    }

    private static func fetchSpeech(_ text: String) async -> Data? {
        let settings = AppSettings.shared
        guard !settings.openAIKey.isEmpty, let url = URL(string: "https://api.openai.com/v1/audio/speech") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("Bearer \(settings.openAIKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "model": settings.cursorOpenAIVoiceModel.trimmed.isEmpty ? "gpt-4o-mini-tts" : settings.cursorOpenAIVoiceModel.trimmed,
            "voice": settings.cursorOpenAIVoice.trimmed.isEmpty ? "marin" : settings.cursorOpenAIVoice.trimmed,
            "input": text,
            "response_format": "mp3",
            "instructions": "Warm, clear and brisk, like a friendly expert sitting next to the listener.",
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, response) = try await HTTP.session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                Log.error("OpenAI speech failed: \(HTTP.errorMessage(data, status: (response as? HTTPURLResponse)?.statusCode ?? 0, provider: "OpenAI"))")
                return nil
            }
            return data
        } catch {
            if !(error is CancellationError) { Log.error("OpenAI speech failed: \(error.localizedDescription)") }
            return nil
        }
    }

    // MARK: Text

    /// The next whole sentence in the buffer, if there is one.
    private func nextSentence() -> String? {
        let characters = Array(buffer)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "\n", index > 0 {
                return take(index + 1)
            }
            if ".!?".contains(character), index + 1 < characters.count, characters[index + 1].isWhitespace, index >= 12 {
                // Not after a lone initial or a common abbreviation ("e.g.", "Dr.").
                let before = String(characters[max(0, index - 4)..<index]).lowercased()
                if !(before.hasSuffix(" e.g") || before.hasSuffix(" i.e") || before.hasSuffix(" dr") || before.hasSuffix(" vs")) {
                    return take(index + 1)
                }
            }
            index += 1
        }
        if characters.count > 240, let cut = buffer.lastIndex(where: { $0 == "," || $0 == ";" || $0 == " " }) {
            return take(buffer.distance(from: buffer.startIndex, to: cut) + 1)
        }
        return nil
    }

    private func take(_ count: Int) -> String {
        let end = buffer.index(buffer.startIndex, offsetBy: count)
        let sentence = String(buffer[..<end])
        buffer.removeSubrange(..<end)
        return sentence
    }

    /// Strips markdown and other things that shouldn't be read aloud.
    static func clean(_ text: String) -> String {
        var result = text
        result = result.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        result = result.replacingOccurrences(of: #"https?://\S+"#, with: "the link", options: .regularExpression)
        result = result.replacingOccurrences(of: #"(?m)^\s*([-*•]|\d+\.)\s+"#, with: "", options: .regularExpression)
        for mark in ["**", "__", "`", "#"] { result = result.replacingOccurrences(of: mark, with: "") }
        result = result.replacingOccurrences(of: #"(?<=\s|^)\*(?=\S)|(?<=\S)\*(?=\s|$)"#, with: "", options: .regularExpression)
        return result.trimmed
    }

    /// The end of a long live caption, cut at a word.
    private static func tail(of text: String, limit: Int = 260) -> String {
        guard text.count > limit else { return text }
        let start = text.index(text.endIndex, offsetBy: -limit)
        let cut = text[start...].firstIndex(of: " ").map { text.index(after: $0) } ?? start
        return "…" + text[cut...]
    }

    private static func readingTime(_ text: String, perWordOnly: Bool) -> TimeInterval {
        let words = Double(text.split(whereSeparator: \.isWhitespace).count)
        return perWordOnly ? words * 0.24 : min(7, 0.8 + words * 0.24)
    }

    // MARK: Voices

    /// The chosen voice, else the best English voice installed (premium, then enhanced), never a novelty one.
    static func voice(identifier: String) -> AVSpeechSynthesisVoice? {
        if !identifier.isEmpty, let chosen = AVSpeechSynthesisVoice(identifier: identifier) { return chosen }
        return availableVoices().first ?? AVSpeechSynthesisVoice(language: "en-US")
    }

    /// English voices worth offering, best first.
    static func availableVoices() -> [AVSpeechSynthesisVoice] {
        let preferred = Locale.preferredLanguages.first.map { String($0.prefix(2)) } ?? "en"
        let language = preferred == "en" ? "en" : preferred
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix(language) && !$0.voiceTraits.contains(.isNoveltyVoice) && !$0.voiceTraits.contains(.isPersonalVoice) }
            .sorted { a, b in
                if a.quality != b.quality { return a.quality.rawValue > b.quality.rawValue }
                let aUS = a.language == "en-US", bUS = b.language == "en-US"
                if aUS != bUS { return aUS }
                return a.name < b.name
            }
    }
}

extension CursorVoice: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance), text = utterance.speechString
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard self.active.contains(id) else { return }
                self.onCaption?(text)
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        utteranceEnded(ObjectIdentifier(utterance))
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        utteranceEnded(ObjectIdentifier(utterance))
    }

    private nonisolated func utteranceEnded(_ id: ObjectIdentifier) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard self.active.remove(id) != nil else { return }
                self.lineDone()
            }
        }
    }
}

extension CursorVoice: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finished = ObjectIdentifier(player)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let current = self.player, ObjectIdentifier(current) == finished else { return }
                self.player = nil
                self.playing = false
                self.lineDone()
                self.pump()
            }
        }
    }
}
