import AppKit
import AVFoundation
import SwiftUI

/// A lesson as a video: the board drawing itself step by step with the pen moving, each step's words as a caption
/// underneath. It's laid out on an offscreen board (nothing shows on screen), then every frame is rendered and
/// written as H.264 MP4.
enum CursorVideo {
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    static let fps: Int32 = 30
    private static let margin: CGFloat = 28
    private static let captionHeight: CGFloat = 86

    /// Writes `steps` to `url`, replacing any file there. `progress` runs from 0 to 1. Runs on the main actor and
    /// yields between frames, so the app stays responsive while it works.
    @MainActor
    static func export(steps: [[String: Any]], to url: URL, dark: Bool, progress: ((Double) -> Void)? = nil) async throws {
        guard !steps.isEmpty else { throw Failure(errorDescription: "There's nothing to export.") }

        // Lay the lesson out: every stroke, pen move and caption gets its time.
        let overlay = CursorOverlayController()
        overlay.prepareOffscreen(CursorDisplay(id: CGMainDisplayID()), staysPut: true)
        let origin = Date()
        overlay.hold(for: 0.5)
        var captions: [(from: Date, text: String)] = []
        for (index, step) in steps.enumerated() {
            var step = step
            if index == 0 {
                step["clear"] = true
                step["board"] = true
            }
            let spec = CursorDrawSpec(json: step)
            let begin = max(Date(), overlay.drawingEnds)
            overlay.draw(spec)
            if let say = spec.say?.trimmed, !say.isEmpty { captions.append((begin, say)) }
            overlay.hold(for: readingTime(spec.say))
        }
        let length = overlay.drawingEnds.addingTimeInterval(0.6).timeIntervalSince(origin)

        // Freeze it: the overlay tidies up on the wall clock, and the video runs on its own.
        let model = overlay.model
        guard let board = model.board?.flattened else { throw Failure(errorDescription: "Those steps don't draw a board.") }
        let scene = Scene(board: board, inks: model.inks.filter(\.onBoard), moves: model.moves,
                          pen: model.pen.filter(\.onBoard), captions: captions)

        let points = CGSize(width: board.rect.width + margin * 2, height: board.rect.height + margin * 2 + captionHeight)
        let scale = min(2, 1920 / points.width, 1440 / points.height)
        let width = Int((points.width * scale / 2).rounded()) * 2, height = Int((points.height * scale / 2).rounded()) * 2

        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: width * height * 3,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        guard writer.canAdd(input) else { throw Failure(errorDescription: "Couldn't set up the video.") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Failure(errorDescription: "Couldn't start the video.") }
        writer.startSession(atSourceTime: .zero)

        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua) ?? NSApp.effectiveAppearance
        let frames = Int((length * Double(fps)).rounded(.up))
        var last: (buffer: CVPixelBuffer, key: Scene.Key)?
        do {
            for frame in 0..<frames {
                try Task.checkCancellation()
                let date = origin.addingTimeInterval(Double(frame) / Double(fps))
                let key = scene.key(at: date)
                let buffer: CVPixelBuffer
                if let last, last.key == key, !scene.isMoving(at: date) {
                    buffer = last.buffer // nothing changed: the same picture again
                } else {
                    guard let image = render(scene, at: date, size: points, scale: scale, appearance: appearance, dark: dark),
                          let fresh = pixelBuffer(from: image, adaptor: adaptor, width: width, height: height) else {
                        throw Failure(errorDescription: "Couldn't draw frame \(frame).")
                    }
                    buffer = fresh
                }
                last = (buffer, key)
                while !input.isReadyForMoreMediaData {
                    try await Task.sleep(nanoseconds: 4_000_000)
                }
                guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps)) else {
                    throw writer.error ?? Failure(errorDescription: "Couldn't write frame \(frame).")
                }
                progress?(Double(frame + 1) / Double(frames))
                if frame % 2 == 1 { await Task.yield() }
            }
        } catch {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed {
            throw writer.error ?? Failure(errorDescription: "Couldn't finish the video.")
        }
    }

    /// Long enough to read a step's words before the next one starts.
    static func readingTime(_ say: String?) -> TimeInterval {
        let words = say?.split(whereSeparator: \.isWhitespace).count ?? 0
        guard words > 0 else { return 0.7 }
        return min(4, max(1.4, 0.8 + Double(words) * 0.28))
    }

    // MARK: Frames

    /// Everything on the board, frozen when it was laid out.
    struct Scene {
        let board: CursorBoard
        let inks: [CursorInk]
        let moves: [CursorMove]
        let pen: [CursorPenSegment]
        let captions: [(from: Date, text: String)]

        /// What's showing besides the strokes themselves: when this and the motion both stand still, a frame is
        /// the same as the one before.
        struct Key: Equatable {
            var caption: Int
            var pen: CGPoint?
        }

        func caption(at date: Date) -> Int { captions.lastIndex { $0.from <= date } ?? -1 }

        func penPoint(at date: Date) -> CGPoint? { CursorPenSegment.position(pen, at: date)?.point }

        func key(at date: Date) -> Key {
            let point = penPoint(at: date).map { CGPoint(x: ($0.x * 4).rounded() / 4, y: ($0.y * 4).rounded() / 4) }
            return Key(caption: caption(at: date), pen: point)
        }

        /// Whether anything is being drawn, fading, moving or flowing (with a little slack for labels that fade in
        /// just after their stroke).
        func isMoving(at date: Date) -> Bool {
            for ink in inks {
                if date > ink.begin, date < ink.begin.addingTimeInterval(ink.duration + 0.45) { return true }
                if let fade = ink.fadeAt, date > fade, date < fade.addingTimeInterval(0.3) { return true }
                if let live = ink.live, date > live.begin, date < live.begin.addingTimeInterval(live.duration + 0.1) { return true }
                if let ends = ink.flowEnds, date > ink.begin, date < ends { return true }
            }
            return moves.contains { date > $0.begin && date < $0.begin.addingTimeInterval($0.duration + 0.05) }
        }
    }

    /// One frame: the board with the pen, and the caption below it.
    struct Frame: View {
        let scene: Scene
        let date: Date

        var body: some View {
            let rect = scene.board.rect
            let index = scene.caption(at: date)
            VStack(spacing: 0) {
                Canvas { context, _ in
                    context.translateBy(x: CursorVideo.margin - rect.minX, y: CursorVideo.margin - rect.minY)
                    CursorRenderer.render(board: scene.board, inks: scene.inks, moves: scene.moves, at: date, in: &context)
                    if let pen = scene.penPoint(at: date) {
                        let arrow = CursorArrow().path(in: CGRect(x: 0, y: 0, width: 19, height: 19))
                            .offsetBy(dx: pen.x, dy: pen.y)
                        context.fill(arrow, with: .color(Hairline.paper))
                        context.stroke(arrow, with: .color(Hairline.ink), style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
                    }
                }
                .frame(width: rect.width + CursorVideo.margin * 2, height: rect.height + CursorVideo.margin * 2)
                Text(index >= 0 ? scene.captions[index].text : " ")
                    .font(Hairline.font(21, .medium))
                    .foregroundStyle(Hairline.ink)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .padding(.horizontal, CursorVideo.margin * 2)
                    .frame(width: rect.width + CursorVideo.margin * 2, height: CursorVideo.captionHeight, alignment: .top)
            }
            .background(Hairline.paper)
        }
    }

    @MainActor
    private static func render(_ scene: Scene, at date: Date, size: CGSize, scale: CGFloat, appearance: NSAppearance,
                               dark: Bool) -> CGImage? {
        var image: CGImage?
        appearance.performAsCurrentDrawingAppearance {
            let renderer = ImageRenderer(content: Frame(scene: scene, date: date)
                .frame(width: size.width, height: size.height)
                .environment(\.colorScheme, dark ? .dark : .light))
            renderer.scale = scale
            image = renderer.cgImage
        }
        return image
    }

    private static func pixelBuffer(from image: CGImage, adaptor: AVAssetWriterInputPixelBufferAdaptor,
                                    width: Int, height: Int) -> CVPixelBuffer? {
        guard let pool = adaptor.pixelBufferPool else { return nil }
        var made: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let buffer = made else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }

    // MARK: Command line

    /// `Whisper --render-cursor-video <lesson.json> <out.mp4>`: the video export, without the app.
    @MainActor
    static func renderFromCommandLine(file: String, to path: String) async -> Bool {
        guard let data = FileManager.default.contents(atPath: file),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            FileHandle.standardError.write(Data("Can't read a lesson from \(file)\n".utf8))
            return false
        }
        let steps = (json as? [[String: Any]]) ?? (json as? [String: Any]).map(CursorDrawSpec.steps(from:)) ?? []
        let dark = ProcessInfo.processInfo.environment["WHISPER_DARK"] == "1"
        let started = Date()
        do {
            var shown = -1
            try await export(steps: steps, to: URL(fileURLWithPath: path), dark: dark) { fraction in
                let percent = Int(fraction * 100)
                if percent / 10 != shown / 10 {
                    shown = percent
                    print("\(percent)%")
                }
            }
            print(String(format: "Wrote %@ in %.1fs", path, Date().timeIntervalSince(started)))
            return true
        } catch {
            FileHandle.standardError.write(Data("Video export failed: \(error.localizedDescription)\n".utf8))
            return false
        }
    }
}
