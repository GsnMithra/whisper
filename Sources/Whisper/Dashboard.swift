import AppKit
import SwiftUI

// MARK: - Window

enum DashboardPage: String, CaseIterable, Identifiable {
    case home, cursor, insights, dictionary, snippets, style, models, general

    var id: String { rawValue }
    var title: String {
        switch self {
        case .home: return "Home"
        case .cursor: return "Cursor"
        case .insights: return "Insights"
        case .dictionary: return "Dictionary"
        case .snippets: return "Snippets"
        case .style: return "Style"
        case .models: return "Speech & AI"
        case .general: return "Settings"
        }
    }
    /// 01, 02 … as shown in the sidebar index.
    var number: String { String(format: "%02d", (Self.allCases.firstIndex(of: self) ?? 0) + 1) }
}

final class DashboardRouter: ObservableObject {
    static let shared = DashboardRouter()
    @Published var page: DashboardPage = .home
}

enum DashboardWindow {
    static let sidebarWidth: CGFloat = 232

    /// The dashboard window: paper all the way to the edges, a transparent title bar made taller by an empty
    /// compact toolbar. Compact matters: its title bar is exactly twice the traffic lights' center line, so the
    /// header band can be the title bar and everything in it sits on the lights' center line. (The regular
    /// unified style reserves 66 pt but centers the lights 26 pt down, so nothing can line up with them.)
    static func make() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Whisper"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbar = NSToolbar(identifier: "WhisperDashboard")
        window.toolbarStyle = .unifiedCompact
        window.backgroundColor = Hairline.paperNS
        // Find the traffic lights before the content exists, so the header is right from its first frame.
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        DashboardChrome.shared.measure(window)
        let host = NSHostingView(rootView: DashboardView())
        // The header lays itself out from the measured traffic lights, so SwiftUI gets no title-bar safe area:
        // otherwise macOS stretches the pages' scroll views up under the toolbar, over the header.
        host.safeAreaRegions = []
        window.contentView = host
        window.minSize = NSSize(width: 900, height: 620)
        window.isReleasedWhenClosed = false
        let names = [NSWindow.didBecomeKeyNotification, NSWindow.didResizeNotification,
                     NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification]
        for name in names {
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak window] _ in
                guard let window else { return }
                DashboardChrome.shared.measure(window)
                DispatchQueue.main.async { DashboardChrome.shared.measure(window) } // after the title bar's layout
            }
        }
        return window
    }
}

/// Where macOS put the traffic lights, so the header band can sit on exactly the same center line.
final class DashboardChrome: ObservableObject {
    static let shared = DashboardChrome()
    /// A header height that puts the traffic lights on its center line; nil until measured, and in full screen.
    @Published var bandHeight: CGFloat?
    /// The zoom button's right edge, measured from the window's left edge.
    @Published var lightsTrailing: CGFloat = 78

    func measure(_ window: NSWindow) {
        guard !window.styleMask.contains(.fullScreen),
              let close = window.standardWindowButton(.closeButton),
              let zoom = window.standardWindowButton(.zoomButton), !close.isHidden else {
            if bandHeight != nil { bandHeight = nil }
            return
        }
        // Window coordinates start at the bottom-left of the whole window, title bar included.
        let closeFrame = close.convert(close.bounds, to: nil)
        let zoomFrame = zoom.convert(zoom.bounds, to: nil)
        let height = ((window.frame.height - closeFrame.midY) * 2).rounded()
        let trailing = zoomFrame.maxX.rounded()
        if height > 0, bandHeight != height { bandHeight = height }
        if lightsTrailing != trailing { lightsTrailing = trailing }
    }
}

struct DashboardView: View {
    @ObservedObject private var router = DashboardRouter.shared
    @ObservedObject private var chrome = DashboardChrome.shared

    var body: some View {
        VStack(spacing: 0) {
            DashboardHeader(page: router.page,
                            height: chrome.bandHeight ?? 40,
                            logoLeading: chrome.lightsTrailing + 18)
            HairlineRule()
            HStack(spacing: 0) {
                Sidebar(page: $router.page)
                    .frame(width: DashboardWindow.sidebarWidth)
                HairlineRule(vertical: true)
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Hairline.paper)
        .foregroundStyle(Hairline.ink)
        .tint(Hairline.ink)
        .font(Hairline.font(16))
        .frame(minWidth: 900, minHeight: 620)
    }

    @ViewBuilder private var content: some View {
        switch router.page {
        case .home: HomePage()
        case .cursor: CursorPage()
        case .insights: InsightsPage()
        case .dictionary: DictionaryPage()
        case .snippets: SnippetsPage()
        case .style: StylePage()
        case .models: ModelSettings()
        case .general: GeneralSettings()
        }
    }
}

/// The band under the title bar: traffic lights and the logo over the sidebar; the page and Whisper's status
/// over the content. Its height puts the traffic lights on its center line, so everything in it lines up with
/// them. Nothing in it is clickable except the status, so the band still drags the window.
private struct DashboardHeader: View {
    let page: DashboardPage
    let height: CGFloat
    /// Where the logo starts: a clear gap after the traffic lights.
    let logoLeading: CGFloat

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                Color.clear.frame(width: logoLeading)
                if let logo = WhisperLogo.mask {
                    Image(nsImage: logo)
                        .renderingMode(.template)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(height: 14) // the height of the traffic lights
                        .accessibilityLabel("Whisper")
                }
                Spacer(minLength: 0)
            }
            .frame(width: DashboardWindow.sidebarWidth, height: height)

            HStack(spacing: 12) {
                Text(page.number).font(Hairline.font(11, .medium).monospacedDigit()).foregroundStyle(Hairline.inkMuted)
                Text(page.title).hairlineNav(.semibold)
                Spacer(minLength: 16)
                ReadyStatus()
            }
            .padding(.horizontal, Hairline.space3)
        }
        .frame(height: height)
    }
}

/// "● Ready · hold fn" when Whisper can hear and type; otherwise a way to the Settings page.
private struct ReadyStatus: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            let ready = Permissions.accessibility && Permissions.microphone == .authorized
            Button {
                DashboardRouter.shared.page = .general
            } label: {
                HStack(spacing: 8) {
                    StatusDot(filled: ready, size: 7)
                    Text(ready ? "Ready · hold fn" : "Needs permission").hairlineNav(.semibold)
                }
                .foregroundStyle(ready ? Hairline.inkMuted : Hairline.ink)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(ready)
            .help(ready ? "Whisper is listening for the fn key" : "Open Settings to grant permissions")
        }
    }
}

private struct Sidebar: View {
    @Binding var page: DashboardPage
    @ObservedObject private var stats = StatsStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach([DashboardPage.home, .cursor, .insights, .dictionary, .snippets, .style]) { item in
                SidebarItem(page: item, selected: page == item) { page = item }
            }
            Text("Setup").hairlineNav().foregroundStyle(Hairline.inkMuted)
                .padding(.top, Hairline.space3)
                .padding(.bottom, 4)
            ForEach([DashboardPage.models, .general]) { item in
                SidebarItem(page: item, selected: page == item) { page = item }
            }
            Spacer(minLength: Hairline.space3)
            today
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 24)
    }

    /// Today's words, set big at the foot of the sidebar.
    private var today: some View {
        let words = stats.days[StatsStore.key(Date())]?.words ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            HairlineRule()
            Text("Today").hairlineNav().foregroundStyle(Hairline.inkMuted).padding(.top, 10)
            Text(words.formatted()).hairlineNumber(40).lineLimit(1).minimumScaleFactor(0.5)
            Text(words == 1 ? "word dictated" : "words dictated").hairlineCaption().foregroundStyle(Hairline.inkMuted)
        }
    }
}

private struct SidebarItem: View {
    let page: DashboardPage
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(page.number).font(Hairline.font(11, .medium).monospacedDigit())
                Text(page.title).hairlineNav(selected ? .bold : .medium)
                Spacer(minLength: 4)
                if selected { Text("→").font(Hairline.font(14, .medium)) }
            }
            .foregroundStyle(selected || hovering ? Hairline.ink : Hairline.inkMuted)
            .frame(height: 38)
            .overlay(alignment: .bottom) { HairlineRule(color: selected ? Hairline.ink : Hairline.stone) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Page building blocks

/// A page: a display title, an optional lead paragraph, then sections spaced by `space-4`.
struct PageScaffold<Content: View>: View {
    let title: [String]
    var titleSize: CGFloat = 88
    var lead: String?
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: -titleSize * 0.24) {
                    ForEach(Array(title.enumerated()), id: \.offset) { _, line in
                        Text(line).hairlineDisplay(titleSize).lineLimit(1).minimumScaleFactor(0.4)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                if let lead {
                    Text(lead).hairlineBody().foregroundStyle(Hairline.inkMuted)
                        .frame(maxWidth: 560, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 14)
                }
                VStack(alignment: .leading, spacing: Hairline.space4) { content }
                    .padding(.top, Hairline.space4)
            }
            .padding(.horizontal, Hairline.space3)
            .padding(.top, 36)
            .padding(.bottom, 64)
            .frame(maxWidth: 1040, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
    }
}

/// Numbers set big between rules, separated by vertical hairlines.
struct StatBand: View {
    struct Stat {
        let value: String
        let label: String
        var note: String?
    }

    let stats: [Stat]

    var body: some View {
        VStack(spacing: 0) {
            HairlineRule()
            HStack(alignment: .top, spacing: 0) {
                ForEach(Array(stats.enumerated()), id: \.offset) { index, stat in
                    if index > 0 { HairlineRule(color: Hairline.stone, vertical: true) }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(stat.value).hairlineNumber(48).lineLimit(1).minimumScaleFactor(0.5)
                        Text(stat.label).hairlineNav(.semibold)
                        if let note = stat.note {
                            Text(note).hairlineCaption().foregroundStyle(Hairline.inkMuted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.top, 18)
                    .padding(.bottom, 20)
                    .padding(.leading, index == 0 ? 0 : 20)
                    .padding(.trailing, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            HairlineRule()
        }
    }
}

/// What an empty list says instead.
struct EmptyNote: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).hairlineTitle()
            Text(detail).hairlineBody().foregroundStyle(Hairline.inkMuted)
        }
        .padding(.vertical, 28)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A row with an uppercase label on the left and its control on the right, over a stone divider.
struct SettingRow<Content: View>: View {
    let label: String
    var detail: String?
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .center, spacing: Hairline.space3) {
            VStack(alignment: .leading, spacing: 4) {
                Text(label).hairlineNav(.semibold)
                if let detail { Text(detail).hairlineCaption().foregroundStyle(Hairline.inkMuted) }
            }
            .frame(width: 168, alignment: .leading)
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 14)
        .overlay(alignment: .bottom) { HairlineRule(color: Hairline.stone) }
    }
}

/// A sentence with a switch, over a stone divider.
struct SwitchRow: View {
    let title: String
    var detail: String?
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).hairlineBody()
                if let detail { Text(detail).hairlineCaption().foregroundStyle(Hairline.inkMuted) }
            }
        }
        .toggleStyle(HairlineSwitchStyle())
        .padding(.vertical, 14)
        .overlay(alignment: .bottom) { HairlineRule(color: Hairline.stone) }
    }
}

/// The explanation under a section.
struct SectionNote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).hairlineCaption().foregroundStyle(Hairline.inkMuted)
            .frame(maxWidth: 620, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 14)
    }
}

/// Rows that light up on hover: the fill bleeds past the text so the text stays on the page's left edge.
private extension View {
    func hoverRow(_ hovering: Bool, bleed: CGFloat = 12) -> some View {
        padding(.horizontal, bleed)
            .background(hovering ? Hairline.stone.opacity(0.28) : Color.clear)
            .padding(.horizontal, -bleed)
    }
}

enum Format {
    static func compact(_ value: Int) -> String {
        switch value {
        case 1_000_000...: return String(format: "%.1fM", Double(value) / 1_000_000)
        case 10_000...: return String(format: "%.1fK", Double(value) / 1_000)
        default: return value.formatted()
        }
    }

    /// Minutes as a number and a unit, so the number can be set big: (45, "minutes") or (3.2, "hours").
    static func timeSaved(minutes: Int) -> (String, String) {
        minutes >= 60 ? (String(format: "%.1f", Double(minutes) / 60), "Hours saved") : ("\(minutes)", "Minutes saved")
    }
}

// MARK: - Home

private struct HomePage: View {
    @ObservedObject private var stats = StatsStore.shared
    @ObservedObject private var history = HistoryStore.shared
    @State private var showEarlier = false

    private var greeting: [String] {
        let hour = Calendar.current.component(.hour, from: Date())
        let part = hour < 5 ? "Good evening" : hour < 12 ? "Good morning" : hour < 18 ? "Good afternoon" : "Good evening"
        let full = DashboardSnapshots.name ?? NSFullUserName()
        let first = full.split(separator: " ").first.map(String.init) ?? ""
        return first.isEmpty ? ["\(part)."] : ["\(part),", "\(first)."]
    }

    var body: some View {
        let saved = Format.timeSaved(minutes: stats.minutesSaved)
        PageScaffold(title: greeting, titleSize: 76,
                     lead: "Hold fn anywhere and speak. Let go, and it's written where your cursor is. Double-tap fn to talk hands-free.") {
            StatBand(stats: [
                .init(value: Format.compact(stats.totalWords), label: "Words dictated"),
                .init(value: stats.wordsPerMinute > 0 ? "\(stats.wordsPerMinute)" : "–", label: "Words per minute"),
                .init(value: "\(stats.currentStreak)", label: stats.currentStreak == 1 ? "Day streak" : "Days in a row"),
                .init(value: saved.0, label: saved.1, note: "Compared with typing"),
            ])
            HairlineSection(title: "Today", detail: "\(today.count) dictation\(today.count == 1 ? "" : "s")") {
                if today.isEmpty {
                    EmptyNote(title: "Nothing yet today.", detail: "Hold fn in any text field and start talking.")
                } else {
                    EntryList(entries: today)
                }
            }
            if !earlier.isEmpty {
                HairlineSection(title: "Earlier") {
                    Button(showEarlier ? "Hide" : "Show \(earlier.count)") {
                        withAnimation(.easeOut(duration: 0.2)) { showEarlier.toggle() }
                    }
                    .hairlineButton(.secondary)
                } content: {
                    if showEarlier {
                        ForEach(earlierByDay, id: \.0) { day, entries in
                            Text(day.formatted(.dateTime.weekday(.wide).day().month(.wide)))
                                .hairlineNav(.semibold).foregroundStyle(Hairline.inkMuted)
                                .padding(.top, 24)
                                .padding(.bottom, 2)
                            EntryList(entries: entries)
                        }
                    }
                }
            }
        }
    }

    private var today: [HistoryEntry] {
        history.entries.filter { Calendar.current.isDateInToday($0.date) }.sorted { $0.date > $1.date }
    }

    private var earlier: [HistoryEntry] {
        history.entries.filter { !Calendar.current.isDateInToday($0.date) }.sorted { $0.date > $1.date }
    }

    private var earlierByDay: [(Date, [HistoryEntry])] {
        let groups = Dictionary(grouping: earlier.prefix(100)) { Calendar.current.startOfDay(for: $0.date) }
        return groups.keys.sorted(by: >).map { ($0, groups[$0]!) }
    }
}

private struct EntryList: View {
    let entries: [HistoryEntry]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                EntryRow(entry: entry)
                if index < entries.count - 1 { HairlineRule(color: Hairline.stone) }
            }
        }
    }
}

private struct EntryRow: View {
    let entry: HistoryEntry
    @State private var hovering = false
    @State private var showHeard = false
    @State private var copied = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 24) {
            VStack(alignment: .leading, spacing: 5) {
                Text(entry.date.formatted(.dateTime.hour().minute()))
                    .font(Hairline.font(12, .semibold).monospacedDigit())
                if let app = entry.app {
                    Text(app).hairlineNav().foregroundStyle(Hairline.inkMuted).lineLimit(1)
                }
            }
            .frame(width: 88, alignment: .leading)

            VStack(alignment: .leading, spacing: 10) {
                Text(entry.text).hairlineBody().textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if showHeard, entry.raw != entry.text {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("Heard").hairlineNav(.semibold)
                        Text(entry.raw).hairlineCaption().textSelection(.enabled)
                    }
                    .foregroundStyle(Hairline.inkMuted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 16) {
                if entry.raw != entry.text {
                    Button(showHeard ? "Hide heard" : "Heard") { showHeard.toggle() }
                        .help("Show what was heard before cleanup")
                }
                Button(copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(entry.text, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                }
                Button("Delete") { HistoryStore.shared.delete(entry) }
                    .help("Delete from history")
            }
            .hairlineButton(.quiet)
            .opacity(hovering || copied || showHeard ? 1 : 0)
        }
        .padding(.vertical, 16)
        .hoverRow(hovering)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

// MARK: - Insights

private struct InsightsPage: View {
    @ObservedObject private var stats = StatsStore.shared

    var body: some View {
        PageScaffold(title: ["Insights"], lead: "How you dictate. Everything here is counted on this Mac.") {
            StatBand(stats: [
                .init(value: stats.wordsPerMinute > 0 ? "\(stats.wordsPerMinute)" : "–", label: "Words per minute",
                      note: stats.wordsPerMinute > 0
                          ? String(format: "%.1f× faster than typing", Double(stats.wordsPerMinute) / 40)
                          : "Dictate a few times to see your speed"),
                .init(value: Format.compact(stats.totalFixes), label: "Fixes made",
                      note: "Fillers removed, corrections applied, punctuation written"),
                .init(value: Format.compact(stats.totalWords), label: "Words dictated",
                      note: milestone ?? "\(stats.wordsThisWeek.formatted()) in the last 7 days"),
            ])
            HairlineSection(title: "Speaking speed", detail: "Words per minute") {
                SpeedScale(wpm: stats.wordsPerMinute).padding(.top, 24)
            }
            HairlineSection(title: "Where you dictate", detail: "By words") {
                usage
            }
            HairlineSection(title: "Activity", detail: "Last 20 weeks") {
                HStack(alignment: .top, spacing: Hairline.space3) {
                    ActivityGrid(days: stats.days)
                    Spacer(minLength: 0)
                    VStack(alignment: .leading, spacing: 22) {
                        streak(stats.currentStreak, stats.currentStreak == 1 ? "Day streak" : "Days in a row")
                        streak(stats.longestStreak, "Longest streak")
                    }
                    .frame(width: 150, alignment: .leading)
                }
                .padding(.top, 20)
            }
        }
    }

    private func streak(_ value: Int, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(value)").hairlineNumber(48)
            Text(label).hairlineNav(.semibold)
        }
    }

    private var milestone: String? {
        let words = stats.totalWords
        switch words {
        case 80_000...: return "That's the length of a novel"
        case 20_000...: return "That's a short book's worth"
        case 5_000...: return "That's about \(words / 500) pages"
        case 1_000...: return "That's about \(max(1, words / 250)) essays"
        default: return nil
        }
    }

    @ViewBuilder private var usage: some View {
        let rows = stats.wordsByCategory().filter { $0.1 > 0 }
        let total = max(1, rows.reduce(0) { $0 + $1.1 })
        if rows.isEmpty {
            EmptyNote(title: "No dictations yet.", detail: "Once you dictate, this shows which kinds of apps you talk to most.")
        } else {
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.0) { index, row in
                    UsageRow(title: row.0.title, fraction: Double(row.1) / Double(total), count: row.2)
                    if index < rows.count - 1 { HairlineRule(color: Hairline.stone) }
                }
            }
        }
    }
}

private struct UsageRow: View {
    let title: String
    let fraction: Double
    let count: Int

    var body: some View {
        HStack(spacing: Hairline.space2) {
            Text(title).hairlineBody().lineLimit(1).frame(width: 200, alignment: .leading)
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Hairline.stone.opacity(0.6))
                    Rectangle().fill(Hairline.ink).frame(width: max(2, proxy.size.width * fraction))
                }
            }
            .frame(height: 4)
            Text("\(Int((fraction * 100).rounded()))%")
                .font(Hairline.font(16, .semibold).monospacedDigit())
                .frame(width: 52, alignment: .trailing)
            Text("\(count.formatted()) \(count == 1 ? "time" : "times")")
                .hairlineCaption().monospacedDigit().foregroundStyle(Hairline.inkMuted)
                .frame(width: 84, alignment: .trailing)
        }
        .padding(.vertical, 14)
    }
}

/// A ruler from 0 to 200 words per minute: your speed as an ink bar, typing speed marked at 40.
private struct SpeedScale: View {
    let wpm: Int
    private let top = 200.0
    private let typing = 40.0

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let x = { (value: Double) in width * min(1, max(0, value / top)) }
            ZStack(alignment: .topLeading) {
                if wpm > 0 {
                    // Right-aligned to the end of the bar, unless the bar is too short to hang it from.
                    let end = x(Double(wpm))
                    Text("You · \(wpm)").hairlineNav(.bold).fixedSize()
                        .frame(width: 140, alignment: end >= 140 ? .trailing : .leading)
                        .position(x: end >= 140 ? end - 70 : 70, y: 6)
                }
                Rectangle().fill(Hairline.stone.opacity(0.6)).frame(width: width, height: 8).offset(y: 20)
                Rectangle().fill(Hairline.ink).frame(width: x(Double(wpm)), height: 8).offset(y: 20)
                Rectangle().fill(Hairline.ink).frame(width: 1, height: 22).offset(x: x(typing), y: 14)
                ForEach(0...10, id: \.self) { step in
                    Rectangle().fill(Hairline.rule)
                        .frame(width: 1, height: step % 2 == 0 ? 8 : 4)
                        .offset(x: min(x(Double(step * 20)), width - 1), y: 34)
                }
                ForEach([0, 40, 80, 120, 160, 200], id: \.self) { value in
                    let label = value == 40 ? "40 typing" : "\(value)"
                    Text(label).hairlineNav(value == 40 ? .semibold : .medium).monospacedDigit()
                        .foregroundStyle(value == 40 ? Hairline.ink : Hairline.inkMuted)
                        .fixedSize()
                        .frame(width: 100, alignment: value == 0 ? .leading : value == 200 ? .trailing : .center)
                        .position(x: value == 0 ? 50 : value == 200 ? width - 50 : x(Double(value)), y: 56)
                }
            }
        }
        .frame(height: 66)
        .accessibilityElement()
        .accessibilityLabel(wpm > 0 ? "\(wpm) words per minute; typing is about 40" : "No speed yet")
    }
}

/// The last 20 weeks, one square per day, darker for days with more words.
private struct ActivityGrid: View {
    let days: [String: DayStats]
    private let weeks = 20
    private let cell: CGFloat = 16
    private let gap: CGFloat = 4

    var body: some View {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let weekday = calendar.component(.weekday, from: today) - calendar.firstWeekday
        let thisWeekStart = calendar.date(byAdding: .day, value: -((weekday + 7) % 7), to: today)!
        let start = calendar.date(byAdding: .weekOfYear, value: -(weeks - 1), to: thisWeekStart)!
        let counts = days.mapValues(\.words)
        let maxWords = max(1, counts.values.max() ?? 1)
        let symbols = calendar.veryShortWeekdaySymbols

        return VStack(alignment: .leading, spacing: 8) {
            // Month names over the week where each month starts.
            HStack(spacing: gap) {
                Color.clear.frame(width: 14)
                ForEach(0..<weeks, id: \.self) { week in
                    let date = calendar.date(byAdding: .day, value: week * 7, to: start)!
                    let previous = calendar.date(byAdding: .day, value: (week - 1) * 7, to: start)!
                    let newMonth = week == 0 || calendar.component(.month, from: date) != calendar.component(.month, from: previous)
                    Text(newMonth ? date.formatted(.dateTime.month(.abbreviated)) : "")
                        .hairlineNav().foregroundStyle(Hairline.inkMuted)
                        .fixedSize()
                        .frame(width: cell, alignment: .leading)
                }
            }
            HStack(alignment: .top, spacing: gap) {
                VStack(spacing: gap) {
                    ForEach(0..<7, id: \.self) { row in
                        Text(row % 2 == 1 ? symbols[(calendar.firstWeekday - 1 + row) % 7] : "")
                            .hairlineNav().foregroundStyle(Hairline.inkMuted)
                            .frame(width: 14, height: cell, alignment: .leading)
                    }
                }
                ForEach(0..<weeks, id: \.self) { week in
                    VStack(spacing: gap) {
                        ForEach(0..<7, id: \.self) { day in
                            let date = calendar.date(byAdding: .day, value: week * 7 + day, to: start)!
                            let words = counts[StatsStore.key(date)] ?? 0
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(color(words: words, max: maxWords, future: date > today))
                                .frame(width: cell, height: cell)
                                .overlay(RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .strokeBorder(date == today ? Hairline.ink : .clear, lineWidth: 1.5))
                                .help("\(date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())): \(words) words")
                        }
                    }
                }
            }
            HStack(spacing: 5) {
                Color.clear.frame(width: 14)
                Text("Less").hairlineNav().foregroundStyle(Hairline.inkMuted)
                ForEach(0...4, id: \.self) { level in
                    RoundedRectangle(cornerRadius: 2, style: .continuous).fill(shade(level)).frame(width: 11, height: 11)
                }
                Text("More").hairlineNav().foregroundStyle(Hairline.inkMuted)
            }
            .padding(.top, 6)
        }
        .fixedSize()
    }

    private func color(words: Int, max: Int, future: Bool) -> Color {
        if future { return .clear }
        guard words > 0 else { return shade(0) }
        let ratio = Double(words) / Double(max)
        return shade(ratio > 0.66 ? 4 : ratio > 0.33 ? 3 : ratio > 0.1 ? 2 : 1)
    }

    private func shade(_ level: Int) -> Color {
        level == 0 ? Hairline.stone.opacity(0.5) : Hairline.ink.opacity([0, 0.28, 0.5, 0.75, 1][level])
    }
}

// MARK: - Dictionary

private struct DictionaryPage: View {
    @ObservedObject private var s = AppSettings.shared
    @State private var newWord = ""
    @State private var search = ""

    private var words: [String] { s.vocabularyTerms }

    var body: some View {
        PageScaffold(title: ["Dictionary"],
                     lead: "Names, companies, jargon and acronyms you use. Whisper listens for them and spells them your way.") {
            HairlineSection(title: "Add words") {
                HStack(alignment: .center, spacing: Hairline.space2) {
                    HairlineField(placeholder: "Kubernetes, Priya, OKRs", text: $newWord, onSubmit: add)
                    Button("Add", action: add)
                        .hairlineButton()
                        .keyboardShortcut(.defaultAction)
                        .disabled(newWord.trimmed.isEmpty)
                }
                .padding(.top, 20)
                SectionNote("Add several at once by separating them with commas.")
            }
            HairlineSection(title: "Your words", detail: "\(words.count) word\(words.count == 1 ? "" : "s")") {
                if words.isEmpty {
                    EmptyNote(title: "No words yet.", detail: "Add the names and terms Whisper should always get right.")
                } else {
                    if words.count > 12 {
                        HairlineField(placeholder: "Search", text: $search, size: 14)
                            .frame(maxWidth: 280)
                            .padding(.top, 16)
                    }
                    let shown = words.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Hairline.space3), count: 3),
                              alignment: .leading, spacing: 0) {
                        ForEach(shown, id: \.self) { word in
                            WordCell(word: word) { remove(word) }
                        }
                    }
                    .padding(.top, 4)
                }
            }
        }
    }

    private func add() {
        let parts = newWord.split(separator: ",").map { String($0).trimmed }.filter { !$0.isEmpty }
        let existing = Set(words.map { $0.lowercased() })
        let fresh = parts.filter { !existing.contains($0.lowercased()) }
        guard !fresh.isEmpty else { newWord = ""; return }
        s.vocabulary = (words + fresh).joined(separator: "\n")
        newWord = ""
    }

    private func remove(_ word: String) {
        s.vocabulary = words.filter { $0 != word }.joined(separator: "\n")
    }
}

private struct WordCell: View {
    let word: String
    let remove: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Text(word).hairlineBody().lineLimit(1).textSelection(.enabled)
            Spacer(minLength: 4)
            Button("Remove", action: remove).hairlineButton(.quiet).opacity(hovering ? 1 : 0)
        }
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { HairlineRule(color: Hairline.stone) }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

// MARK: - Snippets

private struct SnippetsPage: View {
    @ObservedObject private var s = AppSettings.shared
    @State private var trigger = ""
    @State private var expansion = ""

    var body: some View {
        PageScaffold(title: ["Snippets"],
                     lead: "Say a short phrase and Whisper types the full text: your email, a link, a sign-off, a prompt you reuse.") {
            HairlineSection(title: "New snippet") {
                VStack(alignment: .leading, spacing: 4) {
                    SettingRow(label: "When I say") {
                        HairlineField(placeholder: "my calendar link", text: $trigger)
                    }
                    SettingRow(label: "Whisper types") {
                        HairlineField(placeholder: "https://cal.com/you/30min", text: $expansion, multiline: true)
                    }
                    HStack {
                        Spacer()
                        Button("Add snippet") {
                            s.snippets.append(Snippet(trigger: trigger.trimmed, expansion: expansion.trimmed))
                            trigger = ""; expansion = ""
                        }
                        .hairlineButton()
                        .keyboardShortcut(.defaultAction)
                        .disabled(trigger.trimmed.isEmpty || expansion.trimmed.isEmpty)
                    }
                    .padding(.top, 16)
                }
            }
            HairlineSection(title: "Your snippets", detail: "\(s.snippets.count)") {
                if s.snippets.isEmpty {
                    EmptyNote(title: "No snippets yet.", detail: "Add one above, then say its phrase while dictating.")
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(s.snippets.enumerated()), id: \.element.id) { index, snippet in
                            SnippetRow(snippet: snippet) { s.snippets.removeAll { $0.id == snippet.id } }
                            if index < s.snippets.count - 1 { HairlineRule(color: Hairline.stone) }
                        }
                    }
                }
            }
        }
    }
}

private struct SnippetRow: View {
    let snippet: Snippet
    let delete: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Hairline.space2) {
            Text("“\(snippet.trigger)”").hairlineBody(.semibold).frame(width: 200, alignment: .leading)
            Text("→").hairlineBody().foregroundStyle(Hairline.inkMuted)
            Text(snippet.expansion).hairlineBody().foregroundStyle(Hairline.inkMuted)
                .lineLimit(3).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Delete", action: delete).hairlineButton(.quiet).opacity(hovering ? 1 : 0)
        }
        .padding(.vertical, 16)
        .hoverRow(hovering)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

// MARK: - Style

private struct StylePage: View {
    @ObservedObject private var s = AppSettings.shared
    @State private var group: StyleGroup = .personal

    var body: some View {
        PageScaffold(title: ["Style"], lead: "How polished your text should be, depending on where you're writing.") {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 28) {
                    ForEach(StyleGroup.allCases) { item in
                        Button { group = item } label: {
                            Text(item.title).hairlineNav(group == item ? .bold : .medium)
                                .foregroundStyle(group == item ? Hairline.ink : Hairline.inkMuted)
                                .padding(.bottom, 10)
                                .overlay(alignment: .bottom) {
                                    Rectangle().fill(group == item ? Hairline.ink : Color.clear).frame(height: 2)
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(group == item ? .isSelected : [])
                    }
                    Spacer()
                }
                .overlay(alignment: .bottom) { HairlineRule().allowsHitTesting(false) }

                Text("Applies in \(group.apps).").hairlineCaption().foregroundStyle(Hairline.inkMuted)
                    .padding(.top, 14)

                HStack(alignment: .top, spacing: 12) {
                    ForEach(WritingStyle.allCases) { style in
                        StyleOption(style: style, selected: (s.styles[group.rawValue] ?? .formal) == style) {
                            s.styles[group.rawValue] = style
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 24)
            }
            HairlineSection(title: "Your own rules", detail: "Optional") {
                HairlineTextBox(text: $s.customInstructions).padding(.top, 20)
                SectionNote("For example: “Use British spelling.” or “Never use exclamation marks.”")
            }
        }
    }
}

/// One writing style. The chosen one is set in ink, like a pressed key.
private struct StyleOption: View {
    let style: WritingStyle
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(style.title).hairlineTitle().textCase(.uppercase)
                    Spacer()
                    Circle()
                        .fill(selected ? Hairline.paper : Color.clear)
                        .overlay(Circle().strokeBorder(selected ? Hairline.paper : Hairline.ink, lineWidth: 1))
                        .frame(width: 9, height: 9)
                }
                Text(style.detail).hairlineCaption().opacity(0.72).padding(.top, 4)
                Rectangle().fill(selected ? Hairline.paper.opacity(0.35) : Hairline.stone).frame(height: 1)
                    .padding(.vertical, 18)
                Text("“\(style.example)”").hairlineBody().fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .foregroundStyle(selected ? Hairline.paper : Hairline.ink)
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: Hairline.controlRadius, style: .continuous)
                .fill(selected ? Hairline.ink : hovering ? Hairline.stone.opacity(0.3) : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: Hairline.controlRadius, style: .continuous)
                .strokeBorder(selected ? Hairline.ink : Hairline.stone, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Screenshots for development
//
// WHISPER_DATA_DIR=/tmp/x WHISPER_NO_KEYCHAIN=1 Whisper.app/Contents/MacOS/Whisper --render-dashboard <folder>
// Renders every page in light and dark, in the real window. Sample history is added only when
// WHISPER_DATA_DIR points at a scratch folder, so your own history is never touched.

enum DashboardSnapshots {
    /// The name Home greets; screenshots set it with WHISPER_SNAPSHOT_NAME (empty: no name) so yours stays private.
    nonisolated(unsafe) static var name: String?

    @MainActor static func render(to folder: String) {
        _ = NSApplication.shared
        let env = ProcessInfo.processInfo.environment
        name = env["WHISPER_SNAPSHOT_NAME"]
        Permissions.showAsGranted = env["WHISPER_SNAPSHOT_READY"] != nil
        if env["WHISPER_DATA_DIR"] != nil, HistoryStore.shared.entries.isEmpty { addSampleData() }
        let height = Double(env["WHISPER_SNAPSHOT_HEIGHT"] ?? "") ?? 720
        let only = env["WHISPER_SNAPSHOT_PAGES"]?.split(separator: ",").map(String.init)
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)

        for page in DashboardPage.allCases where only == nil || only!.contains(page.rawValue) {
            for (suffix, name) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                DashboardRouter.shared.page = page
                let window = DashboardWindow.make()
                window.appearance = NSAppearance(named: name)
                window.setContentSize(NSSize(width: 1040, height: height))
                window.contentView?.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.5))
                // The frame view includes the title bar and traffic lights.
                guard let view = window.contentView?.superview ?? window.contentView,
                      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
                    view.cacheDisplay(in: view.bounds, to: rep)
                }
                let url = URL(fileURLWithPath: folder).appendingPathComponent("\(page.rawValue)-\(suffix).png")
                try? rep.representation(using: .png, properties: [:])?.write(to: url)
                window.close()
            }
        }

        // The menu-bar logo in each state, at 3× (black: macOS tints it for light and dark menu bars).
        for (name, mode) in [("idle", MenuBarLogo.Mode.idle), ("listening", .recording), ("writing", .processing)] {
            let image = MenuBarLogo.image(mode)
            if let rep = image.representations.compactMap({ $0 as? NSBitmapImageRep }).max(by: { $0.pixelsWide < $1.pixelsWide }),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("menubar-\(name).png"))
            }
        }
    }

    private static func addSampleData() {
        let samples: [(String, String, String, AppCategory)] = [
            ("um can you send me the report by five thirty pm", "Can you send me the report by 5:30 PM?", "Slack", .work),
            ("write a function that returns the users who signed up this week", "Write a function that returns the users who signed up this week.", "Cursor", .ai),
            ("hey are you free for lunch tomorrow", "Hey, are you free for lunch tomorrow?", "Messages", .personal),
            ("hi sarah new paragraph thanks for the update on the budget", "Hi Sarah,\n\nThanks for the update on the budget.", "Mail", .email),
            ("grocery list colon eggs spinach oat milk", "Grocery list:\n- Eggs\n- Spinach\n- Oat milk", "Notes", .documents),
        ]
        let calendar = Calendar.current
        var generator = SystemRandomNumberGenerator()
        for dayOffset in stride(from: 120, through: 0, by: -1) {
            if dayOffset > 9, Int.random(in: 0..<3, using: &generator) == 0 { continue }
            let count = Int.random(in: 1...6, using: &generator)
            for index in 0..<count {
                let sample = samples[(dayOffset + index) % samples.count]
                let date = calendar.date(byAdding: .minute, value: -(dayOffset * 1440 + index * 37 + 5), to: Date())!
                let entry = HistoryEntry(date: date, raw: sample.0, text: sample.1, app: sample.2, bundleID: nil,
                                         category: sample.3, seconds: Double(TextStats.wordCount(sample.0)) / 2.4)
                HistoryStore.shared.add(entry, persist: true)
                StatsStore.shared.record(entry)
            }
        }
    }
}
