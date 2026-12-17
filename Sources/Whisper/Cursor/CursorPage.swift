import AVFoundation
import EventKit
import SwiftUI

extension Notification.Name {
    /// Ask Cursor a typed question (object: the text).
    static let cursorAsk = Notification.Name("CursorAsk")
    /// Play Cursor's drawing demo (object: optional path to a JSON array of draw steps).
    static let cursorDemo = Notification.Name("CursorDemo")
    /// The same, from another process (`Whisper --cursor-demo [steps.json]`). Draws only; never clicks or types.
    static let cursorDemoDistributed = Notification.Name("local.whisper.cursor.demo")
}

/// The dashboard's Cursor page: the two modes, what Cursor needs, which model it thinks with, and how it talks.
struct CursorPage: View {
    @ObservedObject private var s = AppSettings.shared
    @State private var screen = CursorScreen.hasPermission
    @State private var accessibility = Permissions.accessibility
    @State private var microphone = Permissions.microphone
    @State private var calendar = EKEventStore.authorizationStatus(for: .event)
    @State private var question = ""
    @State private var voices: [AVSpeechSynthesisVoice] = []
    @State private var tester: CursorVoice?
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        PageScaffold(title: ["Cursor"], lead: "A second pointer that draws to explain things, talks you through them and does them for you. It appears when you ask and leaves when you're done.") {
            HairlineSection(index: 1, title: "Two modes") {
                HStack(alignment: .top, spacing: 0) {
                    CursorKeyColumn(key: "fn", title: "Dictation", text: "Hold, speak, let go. Whisper types what you said. Nothing else changes.", first: true)
                    HairlineRule(color: Hairline.stone, vertical: true)
                    CursorKeyColumn(key: "fn + Control", title: "Cursor", text: "Hold, ask, let go: Cursor looks at your screen and draws the answer. Tap instead to type.")
                    HairlineRule(color: Hairline.stone, vertical: true)
                    CursorKeyColumn(key: "Esc", title: "Stop", text: "Stops Cursor mid-sentence, or closes its drawing.")
                }
                .fixedSize(horizontal: false, vertical: true)
                SwitchRow(title: "Turn on Cursor", detail: "Off: fn + Control does nothing and fn is only dictation.", isOn: $s.cursorEnabled)
                SwitchRow(title: "Tap to type", detail: "A quick tap of fn + Control opens a box to type your question in. Return asks; Esc closes it.", isOn: $s.cursorChatBox)
                SectionNote("A drawing stays up until you close it with its × or Esc; drag it anywhere. Ask about it and Cursor adds to it, or asks for a new one. Holding fn + Control while Cursor is talking interrupts it.")
                SectionNote("In a drawing's corner: ‹ › step back and forward through it (click the drawing and ← → do the same), ? quizzes you on it, ↺ replays it, ↓ saves it, and the arrows shrink it into a corner or bring it back. Anything that moves gets a timeline along the bottom to play again or drag through, a what-if gets knobs to turn, and an algorithm leaves the trail of its steps. When Cursor marks something on your screen, the board moves aside so it doesn't hide it. Select text in any app before asking and \u{201C}this\u{201D} means that text.")
            }

            HairlineSection(index: 2, title: "Try it") {
                HStack(spacing: Hairline.space2) {
                    Button("Watch a lesson") { NotificationCenter.default.post(name: .cursorDemo, object: nil) }
                        .hairlineButton()
                    Text("Cursor draws the Pythagorean theorem on your screen. No API call, nothing to pay.")
                        .hairlineCaption().foregroundStyle(Hairline.inkMuted)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 14)
                .overlay(alignment: .bottom) { HairlineRule(color: Hairline.stone) }
                SettingRow(label: "Ask by typing", detail: "Same as speaking") {
                    HStack(spacing: Hairline.space2) {
                        HairlineField(placeholder: "Explain how a heat pump works", text: $question) { ask() }
                        Button("Ask", action: ask).hairlineButton().disabled(question.trimmed.isEmpty || s.effectiveCursorProvider == nil)
                    }
                }
            }

            HairlineSection(index: 3, title: "Saved drawings") {
                CursorSavedDrawings()
                SectionNote("Show puts a drawing back on screen to step through or ask about. More › Export video writes it as an MP4, drawn step by step with its narration as captions, next to its picture. Make a cheat sheet puts the drawings shown, all or what you searched for, two to a row on printable pages.")
            }

            HairlineSection(index: 4, title: "Permissions", detail: screen && accessibility && microphone == .authorized ? "All set" : "Action needed") {
                CursorPermissionRow(title: "Screen Recording", detail: "Cursor looks at your screen only after you ask it something. Whisper must be restarted after you allow it.",
                                  granted: screen, buttonTitle: "Allow") {
                    CursorScreen.requestPermission()
                    Permissions.open(.screenRecording)
                }
                CursorPermissionRow(title: "Accessibility", detail: "Lets Cursor press buttons, type and scroll for you, and hear fn + Control.",
                                  granted: accessibility, buttonTitle: "Grant access") {
                    Permissions.promptAccessibility()
                    Permissions.open(.accessibility)
                }
                CursorPermissionRow(title: "Microphone", detail: "Records your question only while you hold the keys.",
                                  granted: microphone == .authorized, buttonTitle: microphone == .notDetermined ? "Allow" : "Open Settings") {
                    if microphone == .notDetermined { Permissions.requestMicrophone { _ in refresh() } } else { Permissions.open(.microphone) }
                }
                CursorPermissionRow(title: "Calendars and Reminders", detail: "Optional. Lets Cursor read your day and add events and reminders. Asked the first time you need it.",
                                  granted: calendar == .fullAccess, buttonTitle: "Open Settings", optional: true) {
                    Permissions.open(.automation)
                }
                SectionNote("Cursor controls apps like Spotify and Music by script, so the first time it does, macOS asks whether Whisper may control that app. Those choices are under Privacy & Security > Automation.")
            }

            HairlineSection(index: 5, title: "Thinking", detail: s.effectiveCursorProvider.map { $0 == .openai ? "OpenAI" : "Claude" } ?? "No key") {
                VStack(spacing: 0) {
                    ForEach(CursorProvider.allCases) { provider in
                        HairlineOption(title: provider.title, detail: provider.detail, selected: s.cursorProvider == provider) {
                            s.cursorProvider = provider
                        }
                        HairlineRule(color: Hairline.stone)
                    }
                }
                if s.effectiveCursorProvider == nil {
                    CursorAttention("Cursor needs an Anthropic or OpenAI key. Add one on the Speech & AI page.") {
                        DashboardRouter.shared.page = .models
                    }
                }
                if s.effectiveCursorProvider != .openai {
                    SettingRow(label: "Claude model") {
                        CursorModelField(text: $s.cursorAnthropicModel, suggestions: ["claude-opus-5-5", "claude-sonnet-5-5", "claude-fable-5-2"])
                    }
                    SwitchRow(title: "Fast mode", detail: "Claude Opus 5.5 answers up to 2.5 times faster, at twice the price.", isOn: $s.cursorFastMode)
                }
                if s.effectiveCursorProvider != .anthropic {
                    SettingRow(label: "OpenAI model") {
                        CursorModelField(text: $s.cursorOpenAIModel, suggestions: ["gpt-6.2-sol", "gpt-6.1-terra", "gpt-6-luna"])
                    }
                }
                SettingRow(label: "Effort") {
                    HStack(spacing: 0) {
                        ForEach(CursorEffort.allCases) { effort in
                            CursorSegment(title: effort.title, selected: s.cursorEffort == effort) { s.cursorEffort = effort }
                        }
                    }
                }
                SectionNote("\(s.cursorEffort.detail). Instructions and earlier steps are cached, so a follow-up or a many-step task costs a fraction of the first request. Screenshots are scaled to what the model actually reads, no more.")
            }

            HairlineSection(index: 6, title: "Doing things") {
                SwitchRow(title: "Let Cursor click, type and scroll for me",
                          detail: s.cursorCanAct
                            ? "Ask it to do something and it does it. Ask it to show you how and it points the way instead."
                            : "Off: Cursor only points, draws and explains, and opens apps and links when you ask.",
                          isOn: $s.cursorCanAct)
                SectionNote("Cursor opens apps, links and files directly, and controls scriptable apps like Spotify, Music and Finder by script, so most tasks take no clicking at all. Buttons and menus are pressed without moving your pointer; when it has to click anywhere else, it puts your pointer back afterwards. It asks before buying, sending, posting or deleting anything you didn't ask for, and never types passwords.")
            }

            HairlineSection(index: 7, title: "Voice") {
                SwitchRow(title: "Talk back", detail: s.cursorSpeaks ? "Cursor speaks and shows captions." : "Captions only: Cursor's words appear as it writes them, silently.",
                          isOn: $s.cursorSpeaks)
                if s.cursorSpeaks {
                    VStack(spacing: 0) {
                        ForEach(CursorVoiceEngine.allCases) { engine in
                            HairlineOption(title: engine.title, detail: engine.detail, selected: s.cursorVoiceEngine == engine) {
                                s.cursorVoiceEngine = engine
                            }
                            HairlineRule(color: Hairline.stone)
                        }
                    }
                    if s.cursorVoiceEngine == .onDevice {
                        SettingRow(label: "Voice") {
                            HairlineMenu(options: [("", "Best available")] + voices.map { ($0.identifier, Self.voiceTitle($0)) },
                                         selection: $s.cursorVoice)
                                .frame(maxWidth: 360)
                        }
                    } else {
                        SettingRow(label: "Voice") {
                            CursorModelField(text: $s.cursorOpenAIVoice, suggestions: ["marin", "cedar", "coral", "sage", "ash", "verse"])
                        }
                        if s.openAIKey.isEmpty {
                            CursorAttention("OpenAI voices need an OpenAI key. Until then Cursor uses this Mac's voice.") {
                                DashboardRouter.shared.page = .models
                            }
                        }
                    }
                    HStack(spacing: Hairline.space2) {
                        Button("Test voice", action: testVoice).hairlineButton(.secondary)
                        Spacer()
                    }
                    .padding(.vertical, 14)
                    SectionNote("For the most natural voice on this Mac, download a Premium voice in System Settings > Accessibility > Spoken Content > System Voice > Manage Voices.")
                }
            }

            HairlineSection(index: 8, title: "Privacy") {
                Text("Cursor sees nothing until you hold fn + Control. Then it sends one screenshot of the display you're on, any text you've selected, and your question to Claude or OpenAI using your own key, and more screenshots only while it's working on what you asked. Whisper keeps none of them. Cursor's pointer and drawings are hidden from screenshots and screen sharing.")
                    .hairlineBody().foregroundStyle(Hairline.inkMuted)
                    .frame(maxWidth: 620, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 14)
            }
        }
        .onAppear {
            voices = CursorVoice.availableVoices()
            refresh()
        }
        .onReceive(timer) { _ in refresh() }
    }

    private func refresh() {
        screen = CursorScreen.hasPermission
        accessibility = Permissions.accessibility
        microphone = Permissions.microphone
        calendar = EKEventStore.authorizationStatus(for: .event)
    }

    private func ask() {
        let text = question.trimmed
        guard !text.isEmpty, s.effectiveCursorProvider != nil else { return }
        question = ""
        NotificationCenter.default.post(name: .cursorAsk, object: text)
    }

    private func testVoice() {
        let voice = tester ?? CursorVoice()
        tester = voice
        voice.stop()
        voice.begin()
        voice.line("Hi, I'm Cursor. Hold function and control, and ask me anything about what's on your screen.")
    }

    private static func voiceTitle(_ voice: AVSpeechSynthesisVoice) -> String {
        let quality: String
        switch voice.quality {
        case .premium: quality = " · Premium"
        case .enhanced: quality = " · Enhanced"
        default: quality = ""
        }
        return "\(voice.name) (\(voice.language))\(quality)"
    }
}

/// Drawings saved from the board, newest first, to show again, open or throw away.
private struct CursorSavedDrawings: View {
    @State private var drawings: [CursorSavedDrawing] = []
    @State private var thumbnails: [String: NSImage] = [:]
    @State private var query = ""
    /// Videos being written, by drawing, and how far along they are.
    @State private var exporting: [String: Double] = [:]
    @State private var failed: Set<String> = []

    private var shown: [CursorSavedDrawing] {
        let query = query.trimmed
        return query.isEmpty ? drawings : drawings.filter { $0.matches(query) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if drawings.count > 3 {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .semibold)).foregroundStyle(Hairline.inkMuted)
                    TextField("Search by title or by what's written on them", text: $query)
                        .textFieldStyle(.plain)
                        .font(Hairline.font(14))
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(Hairline.inkMuted)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear the search")
                    }
                }
                .padding(.vertical, 12)
                .overlay(alignment: .bottom) { HairlineRule(color: Hairline.stone) }
            }
            if drawings.isEmpty {
                Text("Nothing saved yet. Press ↓ in a drawing's corner to keep it: it goes to Pictures › Cursor Drawings and shows up here.")
                    .hairlineBody().foregroundStyle(Hairline.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 14)
                    .overlay(alignment: .bottom) { HairlineRule(color: Hairline.stone) }
            } else if shown.isEmpty {
                Text("No drawing has \u{201C}\(query.trimmed)\u{201D} in its title or on it.")
                    .hairlineBody().foregroundStyle(Hairline.inkMuted)
                    .padding(.vertical, 14)
                    .overlay(alignment: .bottom) { HairlineRule(color: Hairline.stone) }
            } else {
                ForEach(shown.prefix(40)) { drawing in row(drawing) }
            }
            HStack(spacing: Hairline.space2) {
                Button("Open the folder") {
                    try? FileManager.default.createDirectory(at: CursorLibrary.imageFolder, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(CursorLibrary.imageFolder)
                }
                .hairlineButton(.secondary)
                Button(query.trimmed.isEmpty ? "Make a cheat sheet" : "Cheat sheet of these", action: makeCheatSheet)
                    .hairlineButton(.secondary)
                    .disabled(shown.isEmpty)
                    .help("Every drawing shown, two to a row on printable pages, as a PDF next to the pictures")
                Spacer(minLength: 0)
            }
            .padding(.vertical, 14)
        }
        .onAppear(perform: load)
        .onReceive(NotificationCenter.default.publisher(for: .cursorDrawingsChanged)) { _ in load() }
    }

    private func row(_ drawing: CursorSavedDrawing) -> some View {
        HStack(alignment: .center, spacing: 14) {
            Group {
                if let image = thumbnails[drawing.id] {
                    Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                } else {
                    Rectangle().fill(Hairline.stone.opacity(0.4))
                }
            }
            .frame(width: 104, height: 66)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(drawing.title).hairlineBody(.semibold).lineLimit(1)
                Group {
                    if let fraction = exporting[drawing.id] {
                        Text("Making the video… \(Int(fraction * 100))%")
                    } else if failed.contains(drawing.id) {
                        Text("Couldn't make the video")
                    } else {
                        Text(drawing.date.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                .hairlineCaption().foregroundStyle(Hairline.inkMuted)
                .monospacedDigit()
            }
            Spacer(minLength: Hairline.space2)
            Button("Show") { NotificationCenter.default.post(name: .cursorShowDrawing, object: drawing.record) }
                .hairlineButton()
            Button("Open") { NSWorkspace.shared.open(drawing.image) }
                .hairlineButton(.secondary)
            Menu {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([drawing.image]) }
                Button(FileManager.default.fileExists(atPath: drawing.video.path) ? "Export video again" : "Export video") {
                    export(drawing)
                }
                .disabled(exporting[drawing.id] != nil)
                if FileManager.default.fileExists(atPath: drawing.video.path), exporting[drawing.id] == nil {
                    Button("Play video") { NSWorkspace.shared.open(drawing.video) }
                }
                Divider()
                Button("Move to Trash") { CursorLibrary.delete(drawing) }
            } label: {
                Text("More ↓").hairlineNav(.semibold).foregroundStyle(Hairline.ink).contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { HairlineRule(color: Hairline.stone) }
    }

    /// Writes the drawing as an MP4 next to its picture (drawn step by step, with its narration as captions),
    /// then shows it in Finder.
    /// The drawings shown (all of them, or what you searched for), oldest first, as a printable PDF: one click, then it opens.
    private func makeCheatSheet() {
        let search = query.trimmed.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: " ")
        let url = CursorLibrary.imageFolder.appendingPathComponent(search.isEmpty ? "Cheat sheet.pdf" : "Cheat sheet – \(search).pdf")
        do {
            try FileManager.default.createDirectory(at: CursorLibrary.imageFolder, withIntermediateDirectories: true)
            try CursorCheatSheet.make(images: shown.reversed().map(\.image), to: url)
            NSWorkspace.shared.open(url)
        } catch {
            Log.error("Cursor: couldn't make a cheat sheet: \(error)")
        }
    }

    private func export(_ drawing: CursorSavedDrawing) {
        let steps = CursorLibrary.steps(of: drawing)
        guard !steps.isEmpty, exporting[drawing.id] == nil else { return }
        let id = drawing.id, url = drawing.video
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        failed.remove(id)
        exporting[id] = 0
        Task { @MainActor in
            var shown = -1
            do {
                try await CursorVideo.export(steps: steps, to: url, dark: dark) { fraction in
                    let percent = Int(fraction * 100)
                    guard percent != shown else { return }
                    shown = percent
                    exporting[id] = fraction
                }
                exporting[id] = nil
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                exporting[id] = nil
                failed.insert(id)
                Log.error("Cursor: couldn't export a video: \(error.localizedDescription)")
            }
        }
    }

    private func load() {
        drawings = CursorLibrary.list()
        for drawing in drawings.prefix(40) where thumbnails[drawing.id] == nil {
            let id = drawing.id, url = drawing.image
            Task.detached(priority: .utility) {
                guard let data = try? Data(contentsOf: url) else { return }
                await MainActor.run { thumbnails[id] = NSImage(data: data) }
            }
        }
    }
}

/// A shortcut, set big, with what it's for underneath.
private struct CursorKeyColumn: View {
    let key: String
    let title: String
    let text: String
    var first = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(key).hairlineTitle().textCase(.uppercase)
            Text(title).hairlineNav(.bold)
            Text(text).hairlineBody().foregroundStyle(Hairline.inkMuted).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 20)
        .padding(.leading, first ? 0 : 20)
        .padding(.trailing, 20)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

private struct CursorPermissionRow: View {
    let title: String
    let detail: String
    let granted: Bool
    let buttonTitle: String
    var optional = false
    let action: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                StatusDot(filled: granted).padding(.top, 7)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).hairlineBody(.semibold)
                    Text(detail).hairlineCaption().foregroundStyle(Hairline.inkMuted).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: Hairline.space2)
            if granted {
                Text("Granted").hairlineNav(.semibold).foregroundStyle(Hairline.inkMuted)
            } else if optional {
                Button(buttonTitle, action: action).hairlineButton(.secondary)
            } else {
                Button(buttonTitle, action: action).hairlineButton()
            }
        }
        .padding(.vertical, 16)
        .overlay(alignment: .bottom) { HairlineRule(color: Hairline.stone) }
    }
}

/// Something to do first, marked with an open dot, with a way to do it.
private struct CursorAttention: View {
    let text: String
    let action: () -> Void
    init(_ text: String, action: @escaping () -> Void) {
        self.text = text
        self.action = action
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            StatusDot(filled: false, size: 7)
            Text(text).hairlineCaption().fixedSize(horizontal: false, vertical: true)
            Button("Go →", action: action).buttonStyle(.plain).font(Hairline.font(13, .semibold))
            Spacer(minLength: 0)
        }
        .padding(.top, 14)
    }
}

/// A model or voice name you can type, with a menu of known ones.
private struct CursorModelField: View {
    @Binding var text: String
    let suggestions: [String]

    var body: some View {
        HStack(alignment: .center, spacing: Hairline.space2) {
            HairlineField(placeholder: suggestions.first ?? "", text: $text)
            Menu {
                ForEach(suggestions, id: \.self) { option in Button(option) { text = option } }
            } label: {
                Text("Choose ↓").hairlineNav(.semibold).foregroundStyle(Hairline.ink).contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }
}

/// One of a row of mutually exclusive choices: underlined when chosen.
private struct CursorSegment: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title).hairlineNav(selected ? .bold : .medium)
                .foregroundStyle(selected ? Hairline.ink : Hairline.inkMuted)
                .padding(.vertical, 8)
                .padding(.horizontal, 14)
                .overlay(alignment: .bottom) { if selected { Rectangle().fill(Hairline.ink).frame(height: 1) } }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
