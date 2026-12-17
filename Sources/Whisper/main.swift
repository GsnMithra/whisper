import Cocoa

import CoreText

// The on-screen agent was first called Wisp: its old flags (--wisp-demo, --render-wisp-lesson, …) still work.
let arguments = CommandLine.arguments.map { $0.hasPrefix("--") ? $0.replacingOccurrences(of: "wisp", with: "cursor") : $0 }

// Inter Tight ships inside the app (Contents/Resources/Fonts) for the Hairline look.
if let fonts = Bundle.main.resourceURL?.appendingPathComponent("Fonts"),
   let files = try? FileManager.default.contentsOfDirectory(at: fonts, includingPropertiesForKeys: nil) {
    for file in files where ["ttf", "otf"].contains(file.pathExtension.lowercased()) {
        CTFontManagerRegisterFontsForURL(file as CFURL, .process, nil)
    }
}

// Command-line test mode: run the full pipeline on audio files and print the result and timings.
//   Whisper.app/Contents/MacOS/Whisper --transcribe recording.wav [--app "Slack"] [--batch] …
if arguments.contains("--transcribe") || arguments.contains("--clean") {
    CLI.run(arguments)
}

if let index = arguments.firstIndex(of: "--render-overlay"), index + 1 < arguments.count {
    MainActor.assumeIsolated { OverlaySnapshots.render(to: arguments[index + 1]) }
    exit(0)
}

if let index = arguments.firstIndex(of: "--render-cursor"), index + 1 < arguments.count {
    MainActor.assumeIsolated { CursorSnapshots.render(to: arguments[index + 1]) }
    exit(0)
}

// Lists the microphones and which one recording would use, without opening any: --audio-devices
// Lists the microphones and the one recording uses: --audio-devices. With --mic-check, also sets that microphone's
// unit up and closes it again without starting it (nothing is recorded).
if arguments.contains("--audio-devices") || arguments.contains("--mic-check") {
    // Inside the app its own settings are the standard ones; run from a build folder, they're read by name.
    let settings = Bundle.main.bundleIdentifier == "local.whisper.dictation" ? .standard : UserDefaults(suiteName: "local.whisper.dictation")
    let chosen = settings?.string(forKey: "inputDeviceUID") ?? ""
    let current = AudioDevices.defaultInput()
    for device in AudioDevices.inputDevices() {
        let tags = [device.id == current ? "system default" : nil, AudioDevices.isBluetooth(device.id) ? "Bluetooth" : nil,
                    device.uid == chosen ? "chosen in Settings" : nil].compactMap { $0 }
        print("\(device.name)\(tags.isEmpty ? "" : " (" + tags.joined(separator: ", ") + ")")")
    }
    let used = AudioDevices.recordingDevice(chosen: chosen) ?? current
    print("Records with: \(used.flatMap(AudioDevices.name) ?? "none")\(chosen.isEmpty ? " (Automatic)" : "")")
    if arguments.contains("--mic-check") {
        do {
            if let (device, format) = try AudioRecorder.checkSetup(deviceUID: chosen) {
                print("Unit set up on \(AudioDevices.name(device) ?? "?"): \(Int(format.sampleRate)) Hz, " +
                      "\(format.channelCount) channel(s); closed without recording")
            } else {
                print("Unit check skipped: this process may not use the microphone")
            }
        } catch {
            print("Unit check failed: \(error.localizedDescription)")
            exit(1)
        }
    }
    exit(0)
}

// Writes out Cursor's instructions and tools as the model gets them, to read over: --print-cursor-system out.txt [--guide]
if let index = arguments.firstIndex(of: "--print-cursor-system"), index + 1 < arguments.count {
    let canAct = !arguments.contains("--guide")
    let tools = CursorTools.custom(canAct: canAct)
    let schema = (try? JSONSerialization.data(withJSONObject: tools, options: [.prettyPrinted, .sortedKeys]))
        .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    let text = CursorPrompt.system(canAct: canAct, speaks: true) + "\n\n# Tools\n" + schema + "\n\n# Helpers\n" + CursorPrompt.helper
    do {
        try text.write(toFile: arguments[index + 1], atomically: true, encoding: .utf8)
        exit(0)
    } catch {
        print("Couldn't write it: \(error)")
        exit(1)
    }
}

// Plays a lesson (a JSON array of draw steps, or a draw call's input) offline and saves frames through each step.
if let index = arguments.firstIndex(of: "--render-cursor-lesson"), index + 2 < arguments.count {
    let ok = MainActor.assumeIsolated { CursorSnapshots.renderLesson(file: arguments[index + 1], to: arguments[index + 2]) }
    exit(ok ? 0 : 1)
}

// Puts pictures on printable pages, as "Make a cheat sheet" does: --render-cheat-sheet out.pdf a.png b.png …
if let index = arguments.firstIndex(of: "--render-cheat-sheet"), index + 2 < arguments.count {
    do {
        try CursorCheatSheet.make(images: arguments[(index + 2)...].map { URL(fileURLWithPath: $0) },
                                  to: URL(fileURLWithPath: arguments[index + 1]))
        exit(0)
    } catch {
        print("Couldn't make the cheat sheet: \(error)")
        exit(1)
    }
}

// Writes a lesson (a JSON array of draw steps, or a saved drawing's record) as an MP4, as "Export video" does.
if let index = arguments.firstIndex(of: "--render-cursor-video"), index + 2 < arguments.count {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let file = arguments[index + 1], out = arguments[index + 2]
    Task { @MainActor in
        let ok = await CursorVideo.renderFromCommandLine(file: file, to: out)
        exit(ok ? 0 : 1)
    }
    app.run()
}

// Plays Cursor's drawing demo in the running app (optionally your own JSON array of draw steps), then exits.
if let index = arguments.firstIndex(of: "--cursor-demo") {
    let path = index + 1 < arguments.count ? URL(fileURLWithPath: arguments[index + 1]).standardizedFileURL.path : nil
    DistributedNotificationCenter.default().postNotificationName(.cursorDemoDistributed, object: path, userInfo: nil,
                                                                 deliverImmediately: true)
    exit(0)
}

if let index = arguments.firstIndex(of: "--cursor-preview") {
    Keychain.disabled = true // the preview calls no model, so it never needs your keys
    let path = index + 1 < arguments.count ? arguments[index + 1] : nil
    let steps = path.flatMap { FileManager.default.contents(atPath: $0) }
        .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [[String: Any]] }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    MainActor.assumeIsolated { CursorController.preview(steps: steps) }
    app.run()
}

// Opens the chat box for a second, types into it and presses Return, and prints what happened. No model is called.
if arguments.contains("--cursor-chat-check") {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    MainActor.assumeIsolated { CursorChatBox.selfCheck(arguments: arguments) }
    app.run()
}

if let index = arguments.firstIndex(of: "--cursor-ask"), index + 1 < arguments.count {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    MainActor.assumeIsolated { CursorController.askOnce(arguments[index + 1], capturable: arguments.contains("--capturable")) }
    app.run()
}

if let index = arguments.firstIndex(of: "--render-icon"), index + 1 < arguments.count {
    WhisperLogo.writeIconset(to: arguments[index + 1])
    exit(0)
}

if let index = arguments.firstIndex(of: "--render-dashboard"), index + 1 < arguments.count {
    MainActor.assumeIsolated { DashboardSnapshots.render(to: arguments[index + 1]) }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate(demo: arguments.contains("--demo"))
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
