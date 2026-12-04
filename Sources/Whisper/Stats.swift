import Foundation

// MARK: - What kind of app a dictation went into

enum StyleGroup: String, CaseIterable, Identifiable {
    case personal, work, email, other
    var id: String { rawValue }
    var title: String {
        switch self {
        case .personal: return "Personal messages"
        case .work: return "Work messages"
        case .email: return "Email"
        case .other: return "Everything else"
        }
    }
    var apps: String {
        switch self {
        case .personal: return "Messages, WhatsApp, Telegram, Discord, Signal"
        case .work: return "Slack, Teams"
        case .email: return "Mail, Outlook, Gmail, Spark, Superhuman"
        case .other: return "AI chats, code editors, documents and other apps"
        }
    }
}

enum AppCategory: String, CaseIterable, Codable {
    case ai, personal, work, email, documents, other

    var title: String {
        switch self {
        case .ai: return "AI prompts & code"
        case .personal: return "Personal messages"
        case .work: return "Work messages"
        case .email: return "Emails"
        case .documents: return "Documents & notes"
        case .other: return "Other"
        }
    }

    var symbol: String {
        switch self {
        case .ai: return "sparkles"
        case .personal: return "bubble.left.and.bubble.right"
        case .work: return "number"
        case .email: return "envelope"
        case .documents: return "doc.text"
        case .other: return "square.grid.2x2"
        }
    }

    var styleGroup: StyleGroup {
        switch self {
        case .personal: return .personal
        case .work: return .work
        case .email: return .email
        case .ai, .documents, .other: return .other
        }
    }

    private static let byBundle: [(String, AppCategory)] = [
        ("com.anthropic", .ai), ("com.openai", .ai), ("com.todesktop", .ai), ("com.microsoft.VSCode", .ai),
        ("com.exafunction", .ai), ("dev.zed", .ai), ("com.apple.dt.Xcode", .ai), ("com.jetbrains", .ai),
        ("com.apple.Terminal", .ai), ("com.googlecode.iterm2", .ai), ("dev.warp", .ai), ("com.mitchellh.ghostty", .ai),
        ("com.google.antigravity", .ai), ("ai.perplexity", .ai),
        ("com.apple.MobileSMS", .personal), ("net.whatsapp", .personal), ("ru.keepcoder.Telegram", .personal),
        ("org.telegram", .personal), ("com.hnc.Discord", .personal), ("org.whispersystems", .personal),
        ("com.facebook.archon", .personal),
        ("com.tinyspeck.slackmacgap", .work), ("com.microsoft.teams", .work), ("us.zoom", .work),
        ("com.apple.mail", .email), ("com.microsoft.Outlook", .email), ("com.readdle.smartemail", .email),
        ("com.superhuman", .email), ("com.mimestream", .email), ("it.bloop.airmail", .email),
        ("com.apple.Notes", .documents), ("com.apple.iWork", .documents), ("com.microsoft.Word", .documents),
        ("notion.id", .documents), ("md.obsidian", .documents), ("com.craft", .documents), ("com.linear", .documents),
    ]

    /// In a browser the window title says which web app it is.
    private static let byTitle: [(String, AppCategory)] = [
        ("chatgpt", .ai), ("claude", .ai), ("gemini", .ai), ("perplexity", .ai), ("github", .ai),
        ("gmail", .email), ("inbox", .email), ("outlook", .email),
        ("slack", .work), ("teams", .work),
        ("whatsapp", .personal), ("messenger", .personal), ("instagram", .personal), ("discord", .personal),
        ("google docs", .documents), ("notion", .documents), ("docs", .documents),
    ]

    static func classify(bundleID: String?, windowTitle: String?) -> AppCategory {
        if let bundleID, let match = byBundle.first(where: { bundleID.hasPrefix($0.0) }) { return match.1 }
        if let title = windowTitle?.lowercased(), let match = byTitle.first(where: { title.contains($0.0) }) { return match.1 }
        return .other
    }
}

// MARK: - History (~/Library/Application Support/Whisper/history.json)

enum DataLocation {
    /// Where history and stats are kept. WHISPER_DATA_DIR points test runs at a scratch folder.
    static let directory: URL = {
        if let custom = ProcessInfo.processInfo.environment["WHISPER_DATA_DIR"] {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Whisper", isDirectory: true)
    }()
}

struct HistoryEntry: Codable, Identifiable, Hashable {
    var id = UUID()
    var date: Date
    var raw: String
    var text: String
    var app: String?
    var bundleID: String?
    var category: AppCategory = .other
    var seconds: Double = 0
    var words: Int = 0
    var fixes: Int = 0

    init(date: Date, raw: String, text: String, app: String?, bundleID: String?, category: AppCategory,
         seconds: Double) {
        self.date = date
        self.raw = raw
        self.text = text
        self.app = app
        self.bundleID = bundleID
        self.category = category
        self.seconds = seconds
        self.words = TextStats.wordCount(text)
        self.fixes = TextStats.fixes(raw: raw, final: text)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        date = try c.decode(Date.self, forKey: .date)
        raw = try c.decodeIfPresent(String.self, forKey: .raw) ?? ""
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        app = try c.decodeIfPresent(String.self, forKey: .app)
        bundleID = try c.decodeIfPresent(String.self, forKey: .bundleID)
        category = try c.decodeIfPresent(AppCategory.self, forKey: .category) ?? .other
        seconds = try c.decodeIfPresent(Double.self, forKey: .seconds) ?? 0
        words = try c.decodeIfPresent(Int.self, forKey: .words) ?? TextStats.wordCount(text)
        fixes = try c.decodeIfPresent(Int.self, forKey: .fixes) ?? 0
    }
}

enum TextStats {
    static func words(_ text: String) -> [Substring] {
        text.split(whereSeparator: { $0.isWhitespace }).filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }
    }

    static func wordCount(_ text: String) -> Int { words(text).count }

    /// How many words the cleanup changed: words in the final text that don't line up with what was heard.
    static func fixes(raw: String, final: String) -> Int {
        func normalize(_ text: String) -> [String] {
            words(text).map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        }
        let a = normalize(raw), b = normalize(final)
        guard !a.isEmpty, !b.isEmpty, a.count * b.count <= 250_000 else { return 0 }
        var previous = [Int](repeating: 0, count: b.count + 1)
        var current = previous
        for i in 1...a.count {
            for j in 1...b.count {
                current[j] = a[i - 1] == b[j - 1] ? previous[j - 1] + 1 : max(previous[j], current[j - 1])
            }
            swap(&previous, &current)
        }
        return max(a.count, b.count) - previous[b.count]
    }
}

final class HistoryStore: ObservableObject {
    static let shared = HistoryStore()
    @Published private(set) var entries: [HistoryEntry] = []
    private let url: URL
    private let limit = 2_000

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = DataLocation.directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("history.json")
        let legacy = support.appendingPathComponent("Utter/history.json")
        if !FileManager.default.fileExists(atPath: url.path), FileManager.default.fileExists(atPath: legacy.path) {
            try? FileManager.default.moveItem(at: legacy, to: url) // carried over from when the app was called Utter
        }
        if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode([HistoryEntry].self, from: data) {
            entries = decoded
        }
    }

    /// Always kept in memory for the menu's "Recent" list; written to disk only when `persist` is true.
    func add(_ entry: HistoryEntry, persist: Bool) {
        entries.append(entry)
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
        if persist { save() }
    }

    func delete(_ entry: HistoryEntry) {
        entries.removeAll { $0.id == entry.id }
        save()
    }

    func clear() {
        entries = []
        try? FileManager.default.removeItem(at: url)
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - Lifetime stats (~/Library/Application Support/Whisper/stats.json)

struct DayStats: Codable {
    var words = 0
    var dictations = 0
    var seconds = 0.0
    var fixes = 0
    var wordsByCategory: [String: Int] = [:]
    var dictationsByCategory: [String: Int] = [:]
}

/// Totals by day. Kept separately from history so stats survive clearing history or turning it off.
final class StatsStore: ObservableObject {
    static let shared = StatsStore()
    @Published private(set) var days: [String: DayStats] = [:]
    private let url: URL
    private static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private init() {
        let dir = DataLocation.directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("stats.json")
        if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode([String: DayStats].self, from: data) {
            days = decoded
        } else {
            for entry in HistoryStore.shared.entries { add(entry) } // first run: count earlier dictations
            save()
        }
    }

    static func key(_ date: Date) -> String { dayFormat.string(from: date) }

    func record(_ entry: HistoryEntry) {
        add(entry)
        save()
    }

    private func add(_ entry: HistoryEntry) {
        var day = days[Self.key(entry.date)] ?? DayStats()
        day.words += entry.words
        day.dictations += 1
        day.seconds += entry.seconds
        day.fixes += entry.fixes
        day.wordsByCategory[entry.category.rawValue, default: 0] += entry.words
        day.dictationsByCategory[entry.category.rawValue, default: 0] += 1
        days[Self.key(entry.date)] = day
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(days) else { return }
        try? data.write(to: url, options: .atomic)
    }

    // MARK: Summaries

    var totalWords: Int { days.values.reduce(0) { $0 + $1.words } }
    var totalDictations: Int { days.values.reduce(0) { $0 + $1.dictations } }
    var totalFixes: Int { days.values.reduce(0) { $0 + $1.fixes } }
    var totalSeconds: Double { days.values.reduce(0) { $0 + $1.seconds } }

    /// Speaking speed across all dictations.
    var wordsPerMinute: Int {
        totalSeconds > 5 ? Int((Double(totalWords) / (totalSeconds / 60)).rounded()) : 0
    }

    /// Minutes saved compared with typing at 40 words per minute.
    var minutesSaved: Int {
        max(0, Int((Double(totalWords) / 40 - totalSeconds / 60).rounded()))
    }

    func words(in range: ClosedRange<Date>) -> Int {
        days.filter { key, _ in
            guard let date = Self.dayFormat.date(from: key) else { return false }
            return range.contains(date)
        }.reduce(0) { $0 + $1.value.words }
    }

    var wordsThisWeek: Int {
        let start = Calendar.current.date(byAdding: .day, value: -6, to: Calendar.current.startOfDay(for: Date()))!
        return words(in: start...Date())
    }

    func wordsByCategory() -> [(AppCategory, Int, Int)] {
        var words: [String: Int] = [:], count: [String: Int] = [:]
        for day in days.values {
            for (key, value) in day.wordsByCategory { words[key, default: 0] += value }
            for (key, value) in day.dictationsByCategory { count[key, default: 0] += value }
        }
        return AppCategory.allCases
            .map { ($0, words[$0.rawValue] ?? 0, count[$0.rawValue] ?? 0) }
            .sorted { $0.1 > $1.1 }
    }

    /// Consecutive days with at least one dictation, ending today (or yesterday, so the streak isn't
    /// shown as broken before you've dictated today).
    var currentStreak: Int {
        let calendar = Calendar.current
        var day = calendar.startOfDay(for: Date())
        if days[Self.key(day)] == nil { day = calendar.date(byAdding: .day, value: -1, to: day)! }
        var streak = 0
        while days[Self.key(day)] != nil {
            streak += 1
            day = calendar.date(byAdding: .day, value: -1, to: day)!
        }
        return streak
    }

    var longestStreak: Int {
        let dates = days.keys.compactMap { Self.dayFormat.date(from: $0) }.sorted()
        var longest = 0, run = 0
        var previous: Date?
        for date in dates {
            if let previous, Calendar.current.dateComponents([.day], from: previous, to: date).day == 1 {
                run += 1
            } else {
                run = 1
            }
            longest = max(longest, run)
            previous = date
        }
        return longest
    }
}
