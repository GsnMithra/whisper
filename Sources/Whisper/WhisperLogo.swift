import AppKit

/// Whisper's logo (Resources/Logo.png): a black mask, tinted for wherever it appears, in light and dark.
enum WhisperLogo {
    /// The artwork, or nil if it can't be found (then callers fall back to something plain).
    static let mask: NSImage? = load()

    /// Width ÷ height of the artwork.
    static var aspect: CGFloat {
        guard let size = mask?.size, size.height > 0 else { return 1.61 }
        return size.width / size.height
    }

    private static func load() -> NSImage? {
        // WHISPER_LOGO lets the build script use the project's copy before the app bundle exists.
        if let path = ProcessInfo.processInfo.environment["WHISPER_LOGO"], let image = NSImage(contentsOfFile: path) {
            return image
        }
        if let url = Bundle.main.url(forResource: "Logo", withExtension: "png") { return NSImage(contentsOf: url) }
        return nil
    }

    /// Draws into a fresh bitmap, so blend modes only touch what's drawn here.
    static func render(size: NSSize, scale: CGFloat, _ draw: (NSRect) -> Void) -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((size.width * scale).rounded()),
                                   pixelsHigh: Int((size.height * scale).rounded()), bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        let context = NSGraphicsContext(bitmapImageRep: rep)!
        context.imageInterpolation = .high
        NSGraphicsContext.current = context
        draw(NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    /// The logo filled with `color`, `height` points tall.
    static func tinted(_ color: NSColor, height: CGFloat, scale: CGFloat) -> NSBitmapImageRep? {
        guard let mask else { return nil }
        return render(size: NSSize(width: height * aspect, height: height), scale: scale) { rect in
            mask.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
        }
    }

    // MARK: App icon

    /// The app icon: the logo on a rounded tile. Light is ink on paper; dark is paper on near-black.
    static func appIcon(pixels: Int, dark: Bool) -> NSBitmapImageRep {
        let side = CGFloat(pixels)
        return render(size: NSSize(width: side, height: side), scale: 1) { rect in
            // Apple's grid: an 824-pt tile inside a 1024-pt canvas.
            let tile = rect.insetBy(dx: side * 100 / 1024, dy: side * 100 / 1024)
            let shape = NSBezierPath(roundedRect: tile, xRadius: tile.width * 0.225, yRadius: tile.width * 0.225)
            (dark ? NSColor(srgbRed: 0.11, green: 0.11, blue: 0.11, alpha: 1)
                  : NSColor(srgbRed: 0.969, green: 0.965, blue: 0.957, alpha: 1)).setFill()
            shape.fill()
            // A hairline edge so the tile holds its shape on a background of the same tone.
            let edge = NSBezierPath(roundedRect: tile.insetBy(dx: side / 2048, dy: side / 2048),
                                    xRadius: tile.width * 0.225, yRadius: tile.width * 0.225)
            edge.lineWidth = max(1, side / 1024)
            (dark ? NSColor(white: 1, alpha: 0.12) : NSColor(white: 0, alpha: 0.12)).setStroke()
            edge.stroke()

            let ink = dark ? NSColor(srgbRed: 0.929, green: 0.925, blue: 0.918, alpha: 1)
                           : NSColor(srgbRed: 0.149, green: 0.149, blue: 0.149, alpha: 1)
            let width = tile.width * 0.6, height = width / aspect
            let spot = NSRect(x: tile.midX - width / 2, y: tile.midY - height / 2, width: width, height: height)
            // NSImageRep.draw(in:) copies pixels (holes and all); blend it over the tile instead.
            tinted(ink, height: height, scale: 1)?.draw(in: spot, from: .zero, operation: .sourceOver, fraction: 1,
                                                       respectFlipped: false, hints: nil)
        }
    }

    /// The icon for the running app, following the system's light or dark appearance.
    static func appIconImage(dark: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 512, height: 512))
        image.addRepresentation(appIcon(pixels: 1024, dark: dark))
        return image
    }

    /// Writes a full .iconset (Whisper --render-icon <folder>); the build turns it into AppIcon.icns.
    static func writeIconset(to folder: String) {
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for points in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
                let png = appIcon(pixels: points * scale, dark: false).representation(using: .png, properties: [:])
                try? png?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name))
            }
        }
    }
}
