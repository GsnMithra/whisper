import Cocoa

import CoreText

let arguments = CommandLine.arguments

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
