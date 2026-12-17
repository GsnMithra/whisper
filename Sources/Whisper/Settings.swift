import Foundation

/// Where speech becomes text.
enum SpeechEngine: String, CaseIterable, Identifiable {
    case onDevice, openai

    var id: String { rawValue }
    var label: String {
        switch self {
        case .onDevice: return "On this Mac (free, instant, private)"
        case .openai: return "OpenAI (more accurate with accents and jargon)"
        }
    }
}

/// Which language model turns the transcript into written text.
enum CleanupProvider: String, CaseIterable, Identifiable {
    case auto, openai, groq, anthropic, onDevice, off

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "Automatic (lowest-cost one you've set up)"
        case .openai: return "OpenAI"
        case .groq: return "Groq (free tier)"
        case .anthropic: return "Anthropic (Claude)"
        case .onDevice: return "Apple Intelligence on this Mac (free, less accurate)"
        case .off: return "Off: paste exactly what was heard"
        }
    }

    var shortName: String {
        switch self {
        case .auto: return "Automatic"
        case .openai: return "OpenAI"
        case .groq: return "Groq"
        case .anthropic: return "Claude"
        case .onDevice: return "Apple Intelligence"
        case .off: return "Off"
        }
    }
}

/// How formal the written text should be, chosen per kind of app.
enum WritingStyle: String, CaseIterable, Identifiable, Codable {
    case formal, casual, veryCasual

    var id: String { rawValue }
    var title: String {
        switch self {
        case .formal: return "Formal"
        case .casual: return "Casual"
        case .veryCasual: return "Very casual"
        }
    }
    var detail: String {
        switch self {
        case .formal: return "Capitals and full punctuation"
        case .casual: return "Capitals, lighter punctuation"
        case .veryCasual: return "Lowercase, lighter punctuation"
        }
    }
    var example: String {
        switch self {
        case .formal: return "Hey, are you free for lunch tomorrow? Let's do 12 if that works for you."
        case .casual: return "Hey are you free for lunch tomorrow? Let's do 12 if that works for you"
        case .veryCasual: return "hey are you free for lunch tomorrow? let's do 12 if that works for you"
        }
    }
}

/// Which model drives Cursor, the on-screen agent.
enum CursorProvider: String, CaseIterable, Identifiable {
    case auto, anthropic, openai

    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return "Automatic"
        case .anthropic: return "Claude"
        case .openai: return "OpenAI"
        }
    }
    var detail: String {
        switch self {
        case .auto: return "Claude if you've added an Anthropic key, otherwise OpenAI"
        case .anthropic: return "Best at seeing and using the screen. Uses Claude's built-in computer tools"
        case .openai: return "Uses your OpenAI key"
        }
    }
}

/// How hard Cursor thinks before it answers: quicker replies or more careful ones.
enum CursorEffort: String, CaseIterable, Identifiable {
    case low, medium, high

    var id: String { rawValue }
    var title: String {
        switch self {
        case .low: return "Quick"
        case .medium: return "Balanced"
        case .high: return "Thorough"
        }
    }
    var detail: String {
        switch self {
        case .low: return "Answers and moves fastest. Best for pointing and everyday tasks"
        case .medium: return "A little slower, more careful with long tasks"
        case .high: return "Slowest. For tricky, many-step work"
        }
    }
}

/// Where Cursor's spoken replies come from.
enum CursorVoiceEngine: String, CaseIterable, Identifiable {
    case onDevice, openai

    var id: String { rawValue }
    var title: String { self == .onDevice ? "On this Mac" : "OpenAI" }
    var detail: String {
        self == .onDevice ? "Free and instant. Premium voices sound best" : "More natural, a fraction of a cent per reply"
    }
}

struct Snippet: Codable, Identifiable, Hashable {
    var id = UUID()
    var trigger: String
    var expansion: String
}

final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    private let defaults = UserDefaults.standard

    // API keys live in the Keychain, cached here so we read the Keychain once per launch.
    @Published private(set) var openAIKey: String
    @Published private(set) var anthropicKey: String
    @Published private(set) var groqKey: String

    @Published var speechEngine: SpeechEngine { didSet { defaults.set(speechEngine.rawValue, forKey: "speechEngine") } }
    @Published var transcriptionModel: String { didSet { defaults.set(transcriptionModel, forKey: "transcriptionModel") } }
    @Published var languages: String { didSet { defaults.set(languages, forKey: "languages") } }
    @Published var cleanupProvider: CleanupProvider { didSet { defaults.set(cleanupProvider.rawValue, forKey: "cleanupProvider") } }
    @Published var anthropicModel: String { didSet { defaults.set(anthropicModel, forKey: "anthropicModel") } }
    @Published var openAICleanupModel: String { didSet { defaults.set(openAICleanupModel, forKey: "openAICleanupModel") } }
    @Published var groqModel: String { didSet { defaults.set(groqModel, forKey: "groqModel") } }
    @Published var vocabulary: String { didSet { defaults.set(vocabulary, forKey: "vocabulary") } }
    @Published var customInstructions: String { didSet { defaults.set(customInstructions, forKey: "customInstructions") } }
    @Published var inputDeviceUID: String { didSet { defaults.set(inputDeviceUID, forKey: "inputDeviceUID") } }
    @Published var useScreenContext: Bool { didSet { defaults.set(useScreenContext, forKey: "useScreenContext") } }
    @Published var autoPaste: Bool { didSet { defaults.set(autoPaste, forKey: "autoPaste") } }
    @Published var restoreClipboard: Bool { didSet { defaults.set(restoreClipboard, forKey: "restoreClipboard") } }
    @Published var playSounds: Bool { didSet { defaults.set(playSounds, forKey: "playSounds") } }
    @Published var showIdlePill: Bool { didSet { defaults.set(showIdlePill, forKey: "showIdlePill") } }
    /// One of the nine spots, "tl" … "br" (top-left … bottom-right).
    @Published var pillSpot: String { didSet { defaults.set(pillSpot, forKey: "pillSpot") } }
    @Published var saveHistory: Bool { didSet { defaults.set(saveHistory, forKey: "saveHistory") } }
    /// Skip the cleanup model when the transcript is short and already clean.
    @Published var instantMode: Bool { didSet { defaults.set(instantMode, forKey: "instantModeV2") } }
    /// Claude Opus fast mode: faster output at a higher per-token price.
    @Published var anthropicFastMode: Bool { didSet { defaults.set(anthropicFastMode, forKey: "anthropicFastMode") } }
    @Published var styles: [String: WritingStyle] { didSet { save(styles, forKey: "styles") } }
    @Published var snippets: [Snippet] { didSet { save(snippets, forKey: "snippets") } }

    // Cursor, the on-screen agent (hold fn + control).
    /// Off: Whisper is dictation only, and fn + control dictates like fn.
    @Published var cursorEnabled: Bool { didSet { defaults.set(cursorEnabled, forKey: "wispEnabled") } }
    @Published var cursorProvider: CursorProvider { didSet { defaults.set(cursorProvider.rawValue, forKey: "wispProvider") } }
    @Published var cursorAnthropicModel: String { didSet { defaults.set(cursorAnthropicModel, forKey: "wispAnthropicModel") } }
    @Published var cursorOpenAIModel: String { didSet { defaults.set(cursorOpenAIModel, forKey: "wispOpenAIModel") } }
    @Published var cursorEffort: CursorEffort { didSet { defaults.set(cursorEffort.rawValue, forKey: "wispEffort") } }
    /// Claude Opus fast mode for Cursor: faster replies at twice the price.
    @Published var cursorFastMode: Bool { didSet { defaults.set(cursorFastMode, forKey: "wispFastMode") } }
    /// Off: Cursor only points, highlights and draws; the user does the clicking.
    @Published var cursorCanAct: Bool { didSet { defaults.set(cursorCanAct, forKey: "wispCanAct") } }
    @Published var cursorSpeaks: Bool { didSet { defaults.set(cursorSpeaks, forKey: "wispSpeaks") } }
    /// A tap of fn + Control opens a box to type to Cursor in (holding it still talks).
    @Published var cursorChatBox: Bool { didSet { defaults.set(cursorChatBox, forKey: "cursorChatBox") } }
    @Published var cursorVoiceEngine: CursorVoiceEngine { didSet { defaults.set(cursorVoiceEngine.rawValue, forKey: "wispVoiceEngine") } }
    /// An on-device voice identifier; empty picks the best installed voice.
    @Published var cursorVoice: String { didSet { defaults.set(cursorVoice, forKey: "wispVoice") } }
    @Published var cursorOpenAIVoice: String { didSet { defaults.set(cursorOpenAIVoice, forKey: "wispOpenAIVoice") } }
    @Published var cursorOpenAIVoiceModel: String { didSet { defaults.set(cursorOpenAIVoiceModel, forKey: "wispOpenAIVoiceModel") } }

    private init() {
        let d = UserDefaults.standard
        Self.importLegacyDefaults(into: d)
        let env = ProcessInfo.processInfo.environment
        func bool(_ key: String, _ fallback: Bool) -> Bool { d.object(forKey: key) as? Bool ?? fallback }
        func load<T: Decodable>(_ key: String, _ fallback: T) -> T {
            guard let data = d.data(forKey: key), let value = try? JSONDecoder().decode(T.self, from: data) else { return fallback }
            return value
        }

        openAIKey = Keychain.get("openai") ?? env["OPENAI_API_KEY"] ?? ""
        anthropicKey = Keychain.get("anthropic") ?? env["ANTHROPIC_API_KEY"] ?? ""
        groqKey = Keychain.get("groq") ?? env["GROQ_API_KEY"] ?? ""
        speechEngine = SpeechEngine(rawValue: d.string(forKey: "speechEngine") ?? "") ?? .onDevice
        transcriptionModel = d.string(forKey: "transcriptionModel") ?? "gpt-transcribe"
        languages = d.string(forKey: "languages") ?? ""
        cleanupProvider = CleanupProvider(rawValue: d.string(forKey: "cleanupProvider") ?? "") ?? .auto
        anthropicModel = d.string(forKey: "anthropicModel") ?? "claude-opus-5-5"
        openAICleanupModel = d.string(forKey: "openAICleanupModel") ?? "gpt-6-luna"
        groqModel = d.string(forKey: "groqModel") ?? "openai/gpt-oss-20b"
        vocabulary = d.string(forKey: "vocabulary") ?? ""
        customInstructions = d.string(forKey: "customInstructions") ?? ""
        inputDeviceUID = d.string(forKey: "inputDeviceUID") ?? ""
        useScreenContext = bool("useScreenContext", true)
        autoPaste = bool("autoPaste", true)
        restoreClipboard = bool("restoreClipboard", false)
        playSounds = bool("playSounds", true)
        showIdlePill = bool("showIdlePill", true)
        pillSpot = PillSpot(rawValue: d.string(forKey: "pillSpot") ?? "")?.rawValue ?? "mr"
        saveHistory = bool("saveHistory", true)
        instantMode = bool("instantModeV2", false) // off: everything is rewritten as proper written text
        anthropicFastMode = bool("anthropicFastMode", false)
        styles = load("styles", [:])
        snippets = load("snippets", [])
        cursorEnabled = bool("wispEnabled", true)
        cursorProvider = CursorProvider(rawValue: d.string(forKey: "wispProvider") ?? "") ?? .auto
        cursorAnthropicModel = d.string(forKey: "wispAnthropicModel") ?? "claude-opus-5-5"
        cursorOpenAIModel = d.string(forKey: "wispOpenAIModel") ?? "gpt-6.2-sol"
        cursorEffort = CursorEffort(rawValue: d.string(forKey: "wispEffort") ?? "") ?? .low
        cursorFastMode = bool("wispFastMode", false)
        cursorCanAct = bool("wispCanAct", true)
        cursorSpeaks = bool("wispSpeaks", true)
        cursorChatBox = bool("cursorChatBox", true)
        cursorVoiceEngine = CursorVoiceEngine(rawValue: d.string(forKey: "wispVoiceEngine") ?? "") ?? .onDevice
        cursorVoice = d.string(forKey: "wispVoice") ?? ""
        cursorOpenAIVoice = d.string(forKey: "wispOpenAIVoice") ?? "marin"
        cursorOpenAIVoiceModel = d.string(forKey: "wispOpenAIVoiceModel") ?? "gpt-4o-mini-tts"
    }

    /// The provider Cursor actually uses: Automatic prefers Claude, whose computer tools are built for this.
    var effectiveCursorProvider: CursorProvider? {
        switch cursorProvider {
        case .auto:
            if !anthropicKey.isEmpty { return .anthropic }
            if !openAIKey.isEmpty { return .openai }
            return nil
        case .anthropic: return anthropicKey.isEmpty ? nil : .anthropic
        case .openai: return openAIKey.isEmpty ? nil : .openai
        }
    }

    private func save<T: Encodable>(_ value: T, forKey key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    private static let settingKeys = [
        "transcriptionModel", "languages", "cleanupProvider", "anthropicModel", "openAICleanupModel", "vocabulary",
        "customInstructions", "inputDeviceUID", "useScreenContext", "autoPaste", "restoreClipboard", "playSounds",
        "showIdlePill", "saveHistory",
    ]

    /// One time: copies settings saved when the app was called Utter.
    private static func importLegacyDefaults(into d: UserDefaults) {
        guard !d.bool(forKey: "importedLegacySettings") else { return }
        d.set(true, forKey: "importedLegacySettings")
        guard let legacy = UserDefaults(suiteName: Keychain.legacyService) else { return }
        for key in settingKeys where d.object(forKey: key) == nil {
            if let value = legacy.object(forKey: key) { d.set(value, forKey: key) }
        }
    }

    /// One time: copies API keys saved when the app was called Utter into Whisper's own Keychain entries.
    /// macOS asks the user once to allow it, so this runs off the main thread.
    func importLegacyKeys(completion: @escaping () -> Void) {
        let needOpenAI = openAIKey.isEmpty, needAnthropic = anthropicKey.isEmpty
        guard (needOpenAI || needAnthropic), !defaults.bool(forKey: "importedLegacyKeys") else { completion(); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let openAI = needOpenAI ? Keychain.get("openai", service: Keychain.legacyService) : nil
            let anthropic = needAnthropic ? Keychain.get("anthropic", service: Keychain.legacyService) : nil
            DispatchQueue.main.async {
                self.defaults.set(true, forKey: "importedLegacyKeys")
                if let openAI { self.setOpenAIKey(openAI); Log.info("Imported the OpenAI key saved by Utter") }
                if let anthropic { self.setAnthropicKey(anthropic); Log.info("Imported the Anthropic key saved by Utter") }
                completion()
            }
        }
    }

    func setOpenAIKey(_ key: String) {
        let value = key.trimmed
        Keychain.set(value, for: "openai")
        openAIKey = value
    }

    func setAnthropicKey(_ key: String) {
        let value = key.trimmed
        Keychain.set(value, for: "anthropic")
        anthropicKey = value
    }

    func setGroqKey(_ key: String) {
        let value = key.trimmed
        Keychain.set(value, for: "groq")
        groqKey = value
    }

    /// Automatic picks the lowest-cost provider that's set up: OpenAI's small model and Groq's free tier cost
    /// the least per dictation; Claude is used automatically only when it's the only key saved.
    var effectiveCleanupProvider: CleanupProvider {
        switch cleanupProvider {
        case .auto:
            if !openAIKey.isEmpty { return .openai }
            if !groqKey.isEmpty { return .groq }
            if !anthropicKey.isEmpty { return .anthropic }
            if AppleIntelligence.isAvailable { return .onDevice }
            return .off
        default:
            return cleanupProvider
        }
    }

    /// Speech engine actually used: OpenAI needs a key, so without one dictation stays on the Mac.
    var effectiveSpeechEngine: SpeechEngine {
        speechEngine == .openai && openAIKey.isEmpty ? .onDevice : speechEngine
    }

    func style(for category: AppCategory) -> WritingStyle {
        styles[category.styleGroup.rawValue] ?? .formal
    }

    var vocabularyTerms: [String] {
        vocabulary
            .split(whereSeparator: { $0 == "\n" || $0 == "," })
            .map { String($0).trimmed }
            .filter { !$0.isEmpty }
    }

    var languageCodes: [String] {
        languages
            .lowercased()
            .split(whereSeparator: { $0 == "," || $0 == " " || $0 == ";" })
            .map { String($0).trimmed }
            .filter { (2...3).contains($0.count) }
    }
}
