import Foundation
import FoundationModels

// MARK: - One cleanup call

enum Cleanup {
    struct Piece {
        var text: String
        var error: String?
        var skipped = false
        var seconds: Double = 0
    }

    /// Turns one stretch of transcript into written text. `before` is what's already in front of it: the text
    /// at the cursor plus anything dictated moments ago. Never throws: on any failure it returns the
    /// transcript with spoken commands applied, so nothing the user said is lost.
    static func clean(_ raw: String, before: String?, context: DictationContext, config: PipelineConfig) async -> Piece {
        let ruled = SpokenCommands.apply(raw)
        guard !ruled.isEmpty else { return Piece(text: "") }
        let provider = config.provider
        if provider == .off || provider == .auto {
            return Piece(text: capitalizeStart(Prompts.tidy(ruled), before: before), skipped: true)
        }
        // "Okay." or "Go ahead." comes out of speech recognition already written properly: no need to wait for a model.
        if Prompts.isTiny(ruled, before: before, vocabulary: config.vocabulary)
            || (config.instantMode && !Prompts.needsCleanup(ruled, before: before)) {
            return Piece(text: capitalizeStart(Prompts.tidy(ruled), before: before), skipped: true)
        }

        var styled = context
        styled.beforeText = before
        let style = config.style(for: context.category)
        let user = Prompts.cleanupMessage(raw: ruled, context: styled, vocabulary: config.vocabulary,
                                          instructions: config.instructions, includeContext: config.useContext,
                                          style: style, snippetTriggers: config.snippets.map(\.trigger))
        let start = Date()
        do {
            let output: String
            switch provider {
            case .openai:
                // Short pieces go to the fastest model: the more careful ones only pay off on long, messy dictation.
                let model = TextStats.wordCount(ruled) <= OpenAI.shortTextWords
                    ? OpenAI.modelForShortText(config.openAIModel) : config.openAIModel
                output = try await OpenAI.complete(system: Prompts.cleanupSystem, user: user,
                                                   apiKey: config.openAIKey, model: model)
            case .groq:
                output = try await Groq.complete(system: Prompts.cleanupSystem, user: user,
                                                 apiKey: config.groqKey, model: config.groqModel)
            case .anthropic:
                output = try await Anthropic.complete(system: Prompts.cleanupSystem, user: user, apiKey: config.anthropicKey,
                                                      model: config.anthropicModel, fast: config.anthropicFast)
            case .onDevice:
                output = try await AppleIntelligence.complete(system: Prompts.onDeviceSystem, text: ruled)
            case .auto, .off:
                output = ruled
            }
            try Task.checkCancellation()
            var text = Prompts.validate(cleaned: output, raw: ruled)
            if provider == .onDevice { text = capitalizeStart(text, before: before) }
            return Piece(text: text, seconds: Date().timeIntervalSince(start))
        } catch is CancellationError {
            return Piece(text: Prompts.tidy(ruled), error: "cancelled", seconds: Date().timeIntervalSince(start))
        } catch {
            if !Task.isCancelled {
                Log.error("Cleanup failed, using the transcript instead: \(error.localizedDescription)")
            }
            return Piece(text: Prompts.tidy(ruled), error: error.localizedDescription, seconds: Date().timeIntervalSince(start))
        }
    }

    /// Starts with a capital letter unless the text continues a sentence already in front of the cursor,
    /// or starts with something typed in lowercase on purpose (iPhone, npm, file.txt).
    static func capitalizeStart(_ text: String, before: String?) -> String {
        if let last = before?.trimmingCharacters(in: .whitespaces).last, last.isLetter || last.isNumber || last == "," {
            return text
        }
        let firstWord = text.prefix(while: { !$0.isWhitespace })
        guard let first = firstWord.first, first.isLowercase,
              firstWord.allSatisfy({ $0.isLowercase || $0 == "'" || $0 == "’" || ",.!?;:".contains($0) }),
              !firstWord.dropLast().contains(".") else { return text }
        return first.uppercased() + text.dropFirst()
    }

    /// Joins cleaned pieces, keeping list items and paragraphs on their own lines.
    static func join(_ pieces: [String]) -> String {
        var result = ""
        for piece in pieces.map({ $0.trimmed }).filter({ !$0.isEmpty }) {
            guard !result.isEmpty else { result = piece; continue }
            let startsList = piece.range(of: #"^(- |\d+\. )"#, options: .regularExpression) != nil
            let lastLine = result.split(separator: "\n", omittingEmptySubsequences: false).last.map(String.init) ?? ""
            let endsList = lastLine.range(of: #"^(- |\d+\. )"#, options: .regularExpression) != nil
            if startsList { result += "\n" + piece }
            else if endsList { result += "\n\n" + piece }
            else { result += " " + piece }
        }
        return result
    }

    /// Applies the chosen style for the app with plain rules, so it holds even when cleanup was skipped.
    static func applyStyle(_ text: String, _ style: WritingStyle) -> String {
        guard style != .formal, !text.isEmpty else { return text }
        var result = text
        // Lighter punctuation: no period at the very end of a message.
        if result.hasSuffix("."), !result.hasSuffix("..."), !result.contains("\n") { result.removeLast() }
        if style == .veryCasual {
            var output = ""
            var atSentenceStart = true
            var previous: Character = " "
            for (index, character) in result.enumerated() {
                if atSentenceStart, character.isLetter {
                    let rest = result.dropFirst(index)
                    let isI = rest.hasPrefix("I ") || rest.hasPrefix("I'") || rest.hasPrefix("I’") || rest == "I"
                    output.append(isI ? character : Character(character.lowercased()))
                    atSentenceStart = false
                } else {
                    output.append(character)
                    if character == "\n" || (character.isWhitespace && ".?!".contains(previous)) {
                        atSentenceStart = true
                    } else if !character.isWhitespace {
                        atSentenceStart = false
                    }
                }
                previous = character
            }
            result = output
        }
        return result
    }

    /// Replaces spoken snippet triggers ("my email address") with their saved text.
    static func applySnippets(_ text: String, _ snippets: [Snippet]) -> String {
        var result = text
        for snippet in snippets {
            let words = snippet.trigger.trimmed.split(whereSeparator: { $0.isWhitespace })
                .map { NSRegularExpression.escapedPattern(for: String($0)) }
            guard !words.isEmpty, !snippet.expansion.isEmpty else { continue }
            let pattern = #"(?i)(?<![\w])"# + words.joined(separator: #"[\s,]+"#) + #"(?![\w])[.!]?(?=\s|$)"#
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let template = NSRegularExpression.escapedTemplate(for: snippet.expansion)
            result = regex.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result),
                                                    withTemplate: template)
        }
        return result
    }
}

// MARK: - Apple Intelligence on this Mac (free, private, lower quality)

enum AppleIntelligence {
    static var isAvailable: Bool {
        if case .available = SystemLanguageModel.default.availability { return true }
        return false
    }

    static var statusText: String {
        switch SystemLanguageModel.default.availability {
        case .available: return "Available on this Mac"
        case .unavailable(let reason): return "Not available (\(reason))"
        }
    }

    static func complete(system: String, text: String) async throws -> String {
        let session = LanguageModelSession(instructions: system)
        let response = try await session.respond(to: "Transcript:\n\(text)", options: GenerationOptions(temperature: 0))
        return response.content
    }

    static func warmUp() {
        guard isAvailable else { return }
        LanguageModelSession(instructions: Prompts.onDeviceSystem).prewarm()
    }
}

// MARK: - Cleaning up while the user talks

/// Receives finished transcript segments during dictation and cleans them in the background:
/// - after each segment (each pause), it starts cleaning everything not yet cleaned, so if the user lets go
///   of fn right after a pause, the text is already done;
/// - in long dictation, older segments are cleaned for good in chunks of about 60 words, so even after two
///   minutes of talking only the last few sentences are left when fn is released.
/// The most recent segment always stays open, so a correction ("no, Thursday") can still reach it.
/// A chunk can end where the user stopped to think, mid-sentence. So each piece is cleaned together with the
/// last sentence of the piece before it, and that sentence is then taken from the later piece only: every
/// seam falls inside one cleanup call, and a dictation reads as one text however long the pauses were.
final class LiveCleaner {
    private struct Job {
        let raw: String
        let task: Task<Cleanup.Piece, Never>
    }

    /// Splits cleaned text into what's final and its last sentence, which goes on to be cleaned again with
    /// the text that follows it (that sentence may continue there). A trailing list item goes on whole.
    static func carryOver(_ text: String) -> (head: String, last: String) {
        let text = text.trimmed
        let lineStart = text.lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
        let line = text[lineStart...]
        var cut = lineStart
        if line.range(of: #"^(- |\d+\. )"#, options: .regularExpression) == nil {
            // After the last sentence end that's followed by more text on this line.
            let pattern = #"[.!?…]["”’)\]]*\s+(?=\S)"#
            var search = line.startIndex..<line.endIndex
            while let match = line.range(of: pattern, options: .regularExpression, range: search) {
                cut = match.upperBound
                search = match.upperBound..<line.endIndex
            }
        }
        return (String(text[..<cut]).trimmed, String(text[cut...]).trimmed)
    }

    private let config: PipelineConfig
    private let lock = NSLock()
    private var context: DictationContext
    private var segments: [String] = []
    private var frozen = 0          // segments[0..<frozen] belong to finished chunks
    private var chunks: [Job] = []
    private var speculation: Job?
    private var hasContext = false
    private var finishing = false   // fn was released: work in flight is being waited on and must not restart
    private static let chunkWords = 60
    private static let speculateWords = 40

    init(config: PipelineConfig, context: DictationContext) {
        self.config = config
        self.context = context
    }

    var isUseful: Bool { config.provider != .off && config.provider != .auto }

    /// The app and the text around the cursor, read just after fn went down. Cleanup that already started
    /// without them starts again, so it can still fit the text to the cursor.
    func updateContext(_ context: DictationContext) {
        lock.withLock {
            self.context = context
            guard !hasContext, !finishing else { return }
            hasContext = true
            if let stale = speculation {
                stale.task.cancel()
                speculation = start(stale.raw, beforeIndex: frozen)
            }
        }
    }

    func add(segment: String) {
        lock.lock()
        defer { lock.unlock() }
        segments.append(segment)
        guard isUseful else { return }

        let closable = Array(segments[frozen..<(segments.count - 1)])
        if TextStats.wordCount(closable.joined(separator: " ")) >= Self.chunkWords {
            let raw = TranscriptJoin.join(closable)
            chunks.append(start(raw, beforeIndex: frozen))
            frozen = segments.count - 1
        }
        let tail = TranscriptJoin.join(Array(segments[frozen...]))
        if speculation.map({ TranscriptJoin.words($0.raw) }) != TranscriptJoin.words(tail) {
            speculation?.task.cancel()
            speculation = start(tail, beforeIndex: frozen)
        }
    }

    /// The user paused: starts cleaning the best guess of what's been said so far (finished pieces plus the
    /// one still being recognized). If fn is released now, the final transcript usually has the same words,
    /// and this work is used.
    /// Long dictations skip this: their finished pieces are already being cleaned, and every extra request
    /// counts against rate limits (Groq's free tier allows only a few a minute).
    func speculate(soFar: String) {
        lock.lock()
        defer { lock.unlock() }
        guard isUseful, TextStats.wordCount(soFar) <= Self.speculateWords else { return }
        let full = TranscriptJoin.normalized(soFar)
        let frozenRaw = TranscriptJoin.normalized(TranscriptJoin.join(Array(segments[0..<frozen])))
        guard full.hasPrefix(frozenRaw) else { return }
        let tail = TranscriptJoin.withoutStrayLetters(String(full.dropFirst(frozenRaw.count)))
        guard !tail.isEmpty, speculation.map({ TranscriptJoin.words($0.raw) }) != TranscriptJoin.words(tail) else { return }
        speculation?.task.cancel()
        speculation = start(tail, beforeIndex: frozen)
    }

    /// Finishes cleanup once the whole transcript is known. Uses work already done whenever it still matches.
    func finish(fullRaw: String) async -> (text: String, error: String?, skipped: Bool, seconds: Double, chunks: Int) {
        let started = Date()
        let (jobs, tailJob): ([Job], Job) = lock.withLock {
            finishing = true
            let full = TranscriptJoin.normalized(fullRaw)
            guard frozen > 0 else { return ([], reuseOrStart(full, beforeIndex: 0)) }
            let frozenRaw = TranscriptJoin.normalized(TranscriptJoin.join(Array(segments[0..<frozen])))
            guard full.hasPrefix(frozenRaw) else {
                // The final transcript differs from what was streamed: clean everything in one go.
                chunks.forEach { $0.task.cancel() }
                chunks = []
                frozen = 0
                return ([], reuseOrStart(full, beforeIndex: 0))
            }
            let tail = String(full.dropFirst(frozenRaw.count)).trimmed
            return (chunks, reuseOrStart(tail, beforeIndex: frozen))
        }
        var pieces: [Cleanup.Piece] = []
        for job in jobs { pieces.append(await job.task.value) }
        pieces.append(await tailJob.task.value)
        let errors = pieces.compactMap(\.error).filter { $0 != "cancelled" }
        // Each piece's last sentence was cleaned again at the start of the next piece: keep only that copy.
        let texts = pieces.enumerated().map { index, piece in
            index < pieces.count - 1 ? Self.carryOver(piece.text).head : piece.text
        }
        return (Cleanup.join(texts), errors.first, pieces.allSatisfy(\.skipped),
                Date().timeIntervalSince(started), jobs.count + 1)
    }

    func cancel() {
        lock.withLock {
            chunks.forEach { $0.task.cancel() }
            speculation?.task.cancel()
        }
    }

    // Called with `lock` held.
    private func reuseOrStart(_ raw: String, beforeIndex: Int) -> Job {
        // Same words is enough: punctuation and capitals in the transcript are rewritten by cleanup anyway.
        if let speculation, TranscriptJoin.words(speculation.raw) == TranscriptJoin.words(raw) {
            return speculation
        }
        speculation?.task.cancel()
        return start(raw, beforeIndex: beforeIndex)
    }

    // Called with `lock` held. `beforeIndex` > 0 means this piece follows the last chunk in `chunks`.
    private func start(_ raw: String, beforeIndex: Int) -> Job {
        // What's in front of this stretch: the text at the cursor plus what was dictated before it.
        let earlier = TranscriptJoin.join(Array(segments[0..<min(beforeIndex, segments.count)]))
        let cursor = context.beforeText ?? ""
        let before = earlier.isEmpty ? context.beforeText : (cursor.isEmpty ? earlier : cursor + " " + earlier)
        let previous = beforeIndex > 0 ? chunks.last?.task : nil
        let context = self.context
        let config = self.config
        let task = Task.detached(priority: .userInitiated) {
            guard let previous else {
                return await Cleanup.clean(raw, before: before, context: context, config: config)
            }
            // Clean this piece together with the previous piece's last sentence, which it may continue.
            let (head, last) = LiveCleaner.carryOver(await previous.value.text)
            let input = last.isEmpty ? raw : last + " " + raw
            let cleanedBefore = head.isEmpty ? before : (cursor.isEmpty ? head : cursor + " " + head)
            return await Cleanup.clean(input, before: cleanedBefore, context: context, config: config)
        }
        return Job(raw: raw, task: task)
    }
}
