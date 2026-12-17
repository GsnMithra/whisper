import AVFoundation
import ServiceManagement
import SwiftUI

// MARK: - Settings

struct GeneralSettings: View {
    @ObservedObject private var s = AppSettings.shared
    @ObservedObject private var history = HistoryStore.shared
    @State private var accessibility = Permissions.accessibility
    @State private var microphone = Permissions.microphone
    @State private var fnUsage = Permissions.fnKeyUsage
    @State private var devices: [AudioInputDevice] = []
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        PageScaffold(title: ["Settings"], lead: "Permissions, how Whisper behaves, your history and your microphone.") {
            HairlineSection(index: 1, title: "How to use") {
                HStack(alignment: .top, spacing: 0) {
                    KeyColumn(key: "Hold fn", text: "Speak, then let go. Whisper types the text where your cursor is.", first: true)
                    HairlineRule(color: Hairline.stone, vertical: true)
                    KeyColumn(key: "Double-tap fn", text: "Hands-free. Or press Space while holding fn. Press fn again to finish.")
                    HairlineRule(color: Hairline.stone, vertical: true)
                    KeyColumn(key: "Esc", text: "Cancels a dictation. Nothing is typed.")
                }
                .fixedSize(horizontal: false, vertical: true)
            }

            HairlineSection(index: 2, title: "Permissions",
                            detail: accessibility && microphone == .authorized && fnUsage == 0 ? "All set" : "Action needed") {
                PermissionRow(title: "Microphone", detail: "Records your voice only while you're dictating.",
                              granted: microphone == .authorized,
                              buttonTitle: microphone == .notDetermined ? "Allow" : "Open Settings") {
                    if microphone == .notDetermined {
                        Permissions.requestMicrophone { _ in refresh() }
                    } else {
                        Permissions.open(.microphone)
                    }
                }
                PermissionRow(title: "Accessibility", detail: "Lets Whisper notice the fn key and paste into other apps.",
                              granted: accessibility, buttonTitle: "Grant access") {
                    Permissions.promptAccessibility()
                    Permissions.open(.accessibility)
                }
                PermissionRow(title: "fn key",
                              detail: fnUsage == 0
                                  ? "“Press 🌐 key to” is set to Do Nothing."
                                  : "In Keyboard settings, set “Press 🌐 key to” to Do Nothing so macOS doesn't also open emoji or its own dictation.",
                              granted: fnUsage == 0, buttonTitle: "Keyboard settings") {
                    Permissions.open(.keyboard)
                }
            }

            HairlineSection(index: 3, title: "Behavior") {
                SwitchRow(title: "Paste automatically into the focused text field", isOn: $s.autoPaste)
                SwitchRow(title: "Put my previous clipboard back after pasting", isOn: $s.restoreClipboard)
                SwitchRow(title: "Use the app name and text near the cursor",
                          detail: "Improves accuracy with names and context. Read only while you dictate.",
                          isOn: $s.useScreenContext)
                SwitchRow(title: "Play sounds", isOn: $s.playSounds)
                SwitchRow(title: "Show the pill when I'm not dictating",
                          detail: "Whisper keeps running either way, and the pill still appears while you dictate.",
                          isOn: $s.showIdlePill)
                SettingRow(label: "Pill position", detail: PillSpot(rawValue: s.pillSpot)?.title) {
                    PillSpotPicker(selection: $s.pillSpot)
                }
                SwitchRow(title: "Launch at login", isOn: Binding(get: { launchAtLogin }, set: setLaunchAtLogin))
                if let loginError {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("Couldn't change it").hairlineNav(.bold)
                        Text(loginError).hairlineCaption()
                    }
                    .padding(.top, 12)
                }
            }

            HairlineSection(index: 4, title: "History", detail: "\(history.entries.count.formatted()) saved") {
                SwitchRow(title: "Save dictation history on this Mac", isOn: $s.saveHistory)
                HStack {
                    Text("Clearing history keeps your word counts and streak.").hairlineBody().foregroundStyle(Hairline.inkMuted)
                    Spacer(minLength: 16)
                    Button("Clear history") { HistoryStore.shared.clear() }
                        .hairlineButton(.secondary)
                        .disabled(history.entries.isEmpty)
                }
                .padding(.vertical, 14)
                SectionNote("History and stats are stored only on this Mac, in ~/Library/Application Support/Whisper.")
            }

            HairlineSection(index: 5, title: "Microphone") {
                SettingRow(label: "Input") {
                    HairlineMenu(options: [("", "Automatic")] + devices.map { ($0.uid, $0.name) },
                                 selection: $s.inputDeviceUID)
                        .frame(maxWidth: 360)
                }
                SectionNote("Automatic uses the Mac's own microphone while Bluetooth headphones are connected, so they keep playing in full quality. A Bluetooth mic switches them to call quality while you talk.")
            }
        }
        .onAppear { devices = AudioDevices.inputDevices() }
        .onReceive(timer) { _ in refresh() }
    }

    private func refresh() {
        accessibility = Permissions.accessibility
        microphone = Permissions.microphone
        fnUsage = Permissions.fnKeyUsage
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = error.localizedDescription
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}

/// One shortcut, set big, with what it does underneath.
private struct KeyColumn: View {
    let key: String
    let text: String
    var first = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(key).hairlineTitle().textCase(.uppercase)
            Text(text).hairlineBody().foregroundStyle(Hairline.inkMuted).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 20)
        .padding(.leading, first ? 0 : 20)
        .padding(.trailing, 20)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

private struct PermissionRow: View {
    let title: String
    let detail: String
    let granted: Bool
    let buttonTitle: String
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
            } else {
                Button(buttonTitle, action: action).hairlineButton()
            }
        }
        .padding(.vertical, 16)
        .overlay(alignment: .bottom) { HairlineRule(color: Hairline.stone) }
    }
}

/// The screen in miniature: click one of nine spots. Upright on the left and right edges, flat elsewhere,
/// just like the pill.
private struct PillSpotPicker: View {
    @Binding var selection: String

    var body: some View {
        VStack(spacing: 0) {
            ForEach(["t", "m", "b"], id: \.self) { row in
                HStack(spacing: 0) {
                    ForEach(["l", "c", "r"], id: \.self) { column in
                        if let spot = PillSpot(rawValue: row + column) {
                            SpotCell(spot: spot, selected: selection == spot.rawValue) { selection = spot.rawValue }
                        }
                    }
                }
            }
        }
        .padding(4)
        .frame(width: 192, height: 120)
        .overlay(RoundedRectangle(cornerRadius: Hairline.controlRadius, style: .continuous)
            .strokeBorder(Hairline.rule, lineWidth: 1))
    }
}

private struct SpotCell: View {
    let spot: PillSpot
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack(alignment: spot.alignment) {
                Color.clear
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(selected ? Hairline.ink : hovering ? Hairline.graphite : Hairline.stone)
                    .frame(width: spot.vertical ? 5 : 22, height: spot.vertical ? 22 : 5)
                    .padding(6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(spot.title)
        .accessibilityLabel(spot.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Speech & AI

struct ModelSettings: View {
    @ObservedObject private var s = AppSettings.shared
    @State private var openAIDraft = ""
    @State private var anthropicDraft = ""
    @State private var groqDraft = ""
    @State private var openAIResult: String?
    @State private var anthropicResult: String?
    @State private var groqResult: String?
    @State private var testingOpenAI = false
    @State private var testingAnthropic = false
    @State private var testingGroq = false

    var body: some View {
        PageScaffold(title: ["Speech & AI"], lead: "What turns your voice into text, and what writes it properly.") {
            HairlineSection(index: 1, title: "Speech recognition") {
                VStack(spacing: 0) {
                    ForEach(SpeechEngine.allCases) { engine in
                        let label = split(engine.label)
                        HairlineOption(title: label.title, detail: label.detail, selected: s.speechEngine == engine) {
                            s.speechEngine = engine
                        }
                        HairlineRule(color: Hairline.stone)
                    }
                }
                if s.speechEngine == .openai {
                    SettingRow(label: "Model") {
                        SuggestField(text: $s.transcriptionModel, suggestions: ["gpt-transcribe", "gpt-live-transcribe"])
                    }
                    SettingRow(label: "Languages") {
                        HairlineField(placeholder: "Auto-detect, or e.g. en, or en, hi", text: $s.languages)
                    }
                    if s.openAIKey.isEmpty {
                        Attention("Add an OpenAI key below to use it. Until then, speech is recognized on this Mac.")
                    }
                }
                SectionNote("Both engines listen while you talk, so the transcript is ready the moment you let go of fn. On this Mac costs nothing and audio never leaves your computer. OpenAI handles accents, mumbling and jargon better and costs a fraction of a cent per minute.")
            }

            HairlineSection(index: 2, title: "Writing it properly", detail: "Now using \(s.effectiveCleanupProvider.shortName)") {
                VStack(spacing: 0) {
                    ForEach(CleanupProvider.allCases) { provider in
                        let label = split(provider.label)
                        HairlineOption(title: label.title, detail: label.detail, selected: s.cleanupProvider == provider) {
                            s.cleanupProvider = provider
                        }
                        HairlineRule(color: Hairline.stone)
                    }
                }
                SwitchRow(title: "Instant mode", detail: "Skip cleanup for sentences of up to 20 words that look clean. Phrases of three words or fewer always skip it.",
                          isOn: $s.instantMode)
                SectionNote("A language model turns what you said into written text: it removes filler words, applies your corrections (\"Friday, no, Thursday\"), and writes punctuation, numbers, emails and lists properly, while keeping everything you said. It starts while you're still talking, whenever you pause, so the text is usually ready the moment you let go of fn. Short phrases like \"Okay.\" skip it: speech recognition already writes them properly. Automatic uses OpenAI's small model if you have a key (about $0.0001 per dictation), then Groq's free tier, then Claude, then Apple Intelligence.")
            }

            HairlineSection(index: 3, title: "OpenAI") {
                KeyState(saved: !s.openAIKey.isEmpty)
            } content: {
                KeyRow(placeholder: "sk-…", isSaved: !s.openAIKey.isEmpty, draft: $openAIDraft,
                       save: { s.setOpenAIKey(openAIDraft); openAIDraft = "" },
                       remove: { s.setOpenAIKey("") })
                SettingRow(label: "Writing model") {
                    SuggestField(text: $s.openAICleanupModel, suggestions: ["gpt-6-luna", "gpt-6.1-terra", "gpt-6.2-sol"])
                }
                TestRow(title: "Test OpenAI", busy: testingOpenAI, result: openAIResult, action: testOpenAI)
                SectionNote("gpt-6-luna is the fastest and lowest cost. gpt-6.1-terra is a little more careful with long, messy dictation. Pieces of 25 words or fewer always use gpt-6-luna, for speed.")
            }

            HairlineSection(index: 4, title: "Groq · free tier") {
                KeyState(saved: !s.groqKey.isEmpty)
            } content: {
                KeyRow(placeholder: "gsk_…", isSaved: !s.groqKey.isEmpty, draft: $groqDraft,
                       save: { s.setGroqKey(groqDraft); groqDraft = "" },
                       remove: { s.setGroqKey("") })
                SettingRow(label: "Model") {
                    SuggestField(text: $s.groqModel, suggestions: ["openai/gpt-oss-20b", "openai/gpt-oss-120b", "qwen/qwen3.8-27b"])
                }
                TestRow(title: "Test Groq", busy: testingGroq, result: groqResult, action: testGroq)
                SectionNote("Get a free key at console.groq.com. The free tier has daily limits that are generous for dictation.")
            }

            HairlineSection(index: 5, title: "Anthropic") {
                KeyState(saved: !s.anthropicKey.isEmpty)
            } content: {
                KeyRow(placeholder: "sk-ant-…", isSaved: !s.anthropicKey.isEmpty, draft: $anthropicDraft,
                       save: { s.setAnthropicKey(anthropicDraft); anthropicDraft = "" },
                       remove: { s.setAnthropicKey("") })
                SettingRow(label: "Model") {
                    SuggestField(text: $s.anthropicModel, suggestions: ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"])
                }
                SwitchRow(title: "Fast mode for Claude Opus 5.5", detail: "Quicker replies, at twice the price.",
                          isOn: $s.anthropicFastMode)
                TestRow(title: "Test Anthropic", busy: testingAnthropic, result: anthropicResult, action: testAnthropic)
                SectionNote("Claude Opus 5.5 is the most accurate and the most expensive. Claude Haiku 5.5 costs about the same as OpenAI's small model.")
            }

            HairlineSection(index: 6, title: "Apple Intelligence") {
                Text(AppleIntelligence.statusText).hairlineBody().foregroundStyle(Hairline.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 14)
            }
        }
    }

    /// "On this Mac (free, instant, private)" → ("On this Mac", "Free, instant, private").
    private func split(_ label: String) -> (title: String, detail: String?) {
        guard label.hasSuffix(")"), let open = label.range(of: " (") else { return (label, nil) }
        let detail = String(label[open.upperBound..<label.index(before: label.endIndex)])
        return (String(label[..<open.lowerBound]), detail.prefix(1).uppercased() + detail.dropFirst())
    }

    private func testOpenAI() {
        testingOpenAI = true
        openAIResult = nil
        var models = [s.openAICleanupModel.trimmed]
        if s.speechEngine == .openai { models.insert(s.transcriptionModel.trimmed, at: 0) }
        let key = s.openAIKey
        Task {
            let result = await Verify.openAI(key: key, models: models)
            await MainActor.run { openAIResult = result; testingOpenAI = false }
        }
    }

    private func testGroq() {
        testingGroq = true
        groqResult = nil
        let key = s.groqKey
        let model = s.groqModel.trimmed
        Task {
            let result = await Verify.groq(key: key, model: model)
            await MainActor.run { groqResult = result; testingGroq = false }
        }
    }

    private func testAnthropic() {
        testingAnthropic = true
        anthropicResult = nil
        let key = s.anthropicKey
        let model = s.anthropicModel.trimmed
        Task {
            let result = await Verify.anthropic(key: key, model: model)
            await MainActor.run { anthropicResult = result; testingAnthropic = false }
        }
    }
}

/// "● Key saved" / "○ No key", for a section's header.
private struct KeyState: View {
    let saved: Bool

    var body: some View {
        HStack(spacing: 7) {
            StatusDot(filled: saved, size: 7)
            Text(saved ? "Key saved" : "No key").hairlineNav()
        }
        .foregroundStyle(Hairline.inkMuted)
    }
}

/// Something you need to do, marked with an open dot (Hairline has no warning color).
private struct Attention: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            StatusDot(filled: false, size: 7)
            Text(text).hairlineCaption().fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 14)
    }
}

private struct KeyRow: View {
    let placeholder: String
    let isSaved: Bool
    @Binding var draft: String
    let save: () -> Void
    let remove: () -> Void

    var body: some View {
        SettingRow(label: "API key", detail: "Kept in your Keychain") {
            HStack(alignment: .center, spacing: Hairline.space2) {
                HairlineField(placeholder: isSaved ? "Saved. Paste a new key to replace it." : placeholder,
                              text: $draft, secure: true) { if !draft.trimmed.isEmpty { save() } }
                Button("Save", action: save).hairlineButton().disabled(draft.trimmed.isEmpty)
                if isSaved { Button("Remove", action: remove).hairlineButton(.secondary) }
            }
        }
    }
}

/// A free-text model name with a menu of known ones.
private struct SuggestField: View {
    @Binding var text: String
    let suggestions: [String]

    var body: some View {
        HStack(alignment: .center, spacing: Hairline.space2) {
            HairlineField(placeholder: "", text: $text)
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

private struct TestRow: View {
    let title: String
    let busy: Bool
    let result: String?
    let action: () -> Void

    var body: some View {
        HStack(spacing: Hairline.space2) {
            Button(title, action: action).hairlineButton(.secondary).disabled(busy)
            if busy { ProgressView().controlSize(.small) }
            if let result {
                Text(result).hairlineCaption().foregroundStyle(Hairline.inkMuted).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(.vertical, 14)
    }
}
