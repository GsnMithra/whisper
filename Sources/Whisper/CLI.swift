import Foundation

/// Command-line test mode: runs the same pipeline as the fn key and prints timings.
///
///     Whisper --transcribe a.wav [b.wav …] [--engine ondevice|openai] [--model gpt-live-transcribe] [--batch]
///             [--no-pace] [--cleanup openai|groq|anthropic|ondevice|off] [--cleanup-model M] [--instant]
///             [--fast] [--app Slack] [--style formal|casual|verycasual]
///     Whisper --clean "raw transcript" ["another" …] [--cleanup …] [--cleanup-model M]
///
/// Audio is fed at real-time speed, as if spoken live, and "after release" is measured from the end of the
/// file: that's the wait you feel when you let go of fn. --clean skips speech and tests only the cleanup step.
enum CLI {
    private final class Box { var code: Int32 = 0 }

    static func run(_ args: [String]) -> Never {
        var inputs: [String] = []
        var appName: String?
        var batch = false, pace = true, textMode = false
        var config = PipelineConfig.current()
        var style: WritingStyle?
        var index = 1
        func value() -> String? {
            index += 1
            return index < args.count ? args[index] : nil
        }
        while index < args.count {
            switch args[index] {
            case "--transcribe": break
            case "--clean": textMode = true
            case "--app": appName = value()
            case "--batch": batch = true
            case "--no-pace": pace = false
            case "--engine":
                config.speechEngine = value() == "openai" ? .openai : .onDevice
            case "--model": if let v = value() { config.transcriptionModel = v; config.speechEngine = .openai }
            case "--cleanup":
                switch value() {
                case "openai": config.provider = .openai
                case "groq": config.provider = .groq
                case "anthropic": config.provider = .anthropic
                case "ondevice": config.provider = .onDevice
                case "off": config.provider = .off
                default: break
                }
            case "--cleanup-model":
                if let v = value() {
                    switch config.provider {
                    case .anthropic: config.anthropicModel = v
                    case .groq: config.groqModel = v
                    default: config.openAIModel = v
                    }
                }
            case "--instant": config.instantMode = true
            case "--no-instant": config.instantMode = false
            case "--fast": config.anthropicFast = true
            case "--style":
                switch value() {
                case "casual": style = .casual
                case "verycasual", "very": style = .veryCasual
                default: style = .formal
                }
            default: inputs.append(args[index])
            }
            index += 1
        }
        guard !inputs.isEmpty else {
            fputs("Usage: Whisper --transcribe <audio file>… [options]  or  Whisper --clean \"text\"… [options]\n", stderr)
            exit(2)
        }
        if config.speechEngine == .openai && config.openAIKey.isEmpty && !textMode {
            fputs("No OpenAI key for the OpenAI speech engine. Save one in Whisper, or set OPENAI_API_KEY.\n", stderr)
            exit(2)
        }
        let category = AppCategory.classify(bundleID: nil, windowTitle: appName)
        if let style { config.styles[category.styleGroup.rawValue] = style }
        let speech = textMode ? "none" : "\(config.speechDescription) (\(batch ? "upload" : "live"))"
        print("Speech: \(speech) · Cleanup: \(config.cleanupDescription)\(config.instantMode ? " · instant mode" : "")")

        let box = Box()
        let done = DispatchSemaphore(value: 0)
        Task {
            for input in inputs {
                let code = textMode
                    ? await cleanOne(input, appName: appName, config: config)
                    : await runOne(path: input, appName: appName, batch: batch, pace: pace, config: config)
                box.code = max(box.code, code)
            }
            done.signal()
        }
        done.wait()
        exit(box.code)
    }

    private static func cleanOne(_ raw: String, appName: String?, config: PipelineConfig) async -> Int32 {
        var context = DictationContext()
        context.appName = appName
        context.windowTitle = appName
        let start = Date()
        let piece = await Cleanup.clean(raw, before: nil, context: context, config: config)
        var text = Cleanup.applySnippets(piece.text, config.snippets)
        text = Cleanup.applyStyle(text, config.style(for: context.category))
        print("\n  Heard: \(raw)")
        print("  Final: \(text.replacingOccurrences(of: "\n", with: "\n         "))")
        if let error = piece.error { print("  Cleanup error: \(error)") }
        print(String(format: "  %.2f s · %d → %d words", Date().timeIntervalSince(start),
                     TextStats.wordCount(raw), TextStats.wordCount(text)))
        return piece.error == nil ? 0 : 3
    }

    private static func runOne(path: String, appName: String?, batch: Bool, pace: Bool, config: PipelineConfig) async -> Int32 {
        let samples: [Float]
        do {
            samples = try AudioFileLoader.loadMono(URL(fileURLWithPath: path))
        } catch {
            print("\n\(path): could not read audio: \(error.localizedDescription)")
            return 2
        }
        var context = DictationContext()
        context.appName = appName
        context.windowTitle = appName
        let seconds = Double(samples.count) / AudioRecorder.sampleRate
        print(String(format: "\n%@ (%.1f s of audio)", (path as NSString).lastPathComponent, seconds))

        var live: LiveTranscriber?
        var cleaner: LiveCleaner?
        if !batch {
            let transcriber = Pipeline.makeLiveTranscriber(config: config)
            let liveCleaner = LiveCleaner(config: config, context: context)
            let started = Date()
            transcriber.onSegment = { [weak liveCleaner] segment in
                print(String(format: "    %5.1f s  segment: %@", Date().timeIntervalSince(started), segment))
                liveCleaner?.add(segment: segment)
            }
            transcriber.onPause = { [weak liveCleaner] soFar in
                print(String(format: "    %5.1f s  pause, heard so far: %@", Date().timeIntervalSince(started), soFar))
                liveCleaner?.speculate(soFar: soFar)
            }
            transcriber.start()
            let chunk = Int(AudioRecorder.sampleRate) / 10
            var offset = 0
            while offset < samples.count {
                let end = min(offset + chunk, samples.count)
                transcriber.append(Array(samples[offset..<end]))
                offset = end
                if pace { try? await Task.sleep(nanoseconds: 100_000_000) }
            }
            live = transcriber
            cleaner = liveCleaner
        }

        let released = Date()
        do {
            let result = try await Pipeline.run(samples: samples, live: live, cleaner: cleaner, context: context,
                                                config: config)
            let total = Date().timeIntervalSince(released)
            print("  Heard: \(result.raw)")
            print("  Final: \(result.text.replacingOccurrences(of: "\n", with: "\n         "))")
            if let error = result.cleanupError { print("  Cleanup error: \(error)") }
            let cleanup = result.skippedCleanup ? "skipped"
                : String(format: "%.2f s in %d piece%@", result.cleanupSeconds, result.chunks, result.chunks == 1 ? "" : "s")
            print(String(format: "  Ready %.2f s after release · transcript %.2f s (%@) · cleanup %@",
                         total, result.transcribeSeconds, result.streamed ? "live" : "upload", cleanup))
            return result.cleanupError == nil ? 0 : 3
        } catch {
            print("  Error: \(error.localizedDescription)")
            return 1
        }
    }
}
