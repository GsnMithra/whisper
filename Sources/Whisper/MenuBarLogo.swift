import AppKit

/// Whisper's logo in the menu bar. A template image, so macOS colors it for light and dark menu bars.
/// It stays the same while you dictate (the pill shows that); it only fades when a permission is missing.
enum MenuBarLogo {
    enum Mode { case idle, recording, processing, needsSetup }

    private static let logoHeight: CGFloat = 13
    private static let imageHeight: CGFloat = 16

    static func image(_ mode: Mode) -> NSImage {
        guard WhisperLogo.mask != nil else {
            let fallback = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Whisper") ?? NSImage()
            fallback.isTemplate = true
            return fallback
        }
        // Every state has the same width, so nothing in the menu bar shifts.
        let size = NSSize(width: ceil(logoHeight * WhisperLogo.aspect) + 8, height: imageHeight)
        let image = NSImage(size: size)
        for scale in [1, 2, 3] as [CGFloat] {
            image.addRepresentation(WhisperLogo.render(size: size, scale: scale) { rect in draw(mode, in: rect) })
        }
        image.isTemplate = true
        switch mode {
        case .idle: image.accessibilityDescription = "Whisper"
        case .recording: image.accessibilityDescription = "Whisper: listening"
        case .processing: image.accessibilityDescription = "Whisper: writing"
        case .needsSetup: image.accessibilityDescription = "Whisper: needs permission"
        }
        return image
    }

    private static func draw(_ mode: Mode, in rect: NSRect) {
        guard let mask = WhisperLogo.mask else { return }
        func centered(height: CGFloat) -> NSRect {
            let width = height * WhisperLogo.aspect
            return NSRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
        }
        mask.draw(in: centered(height: logoHeight), from: .zero, operation: .sourceOver,
                  fraction: mode == .needsSetup ? 0.35 : 1)
    }
}
