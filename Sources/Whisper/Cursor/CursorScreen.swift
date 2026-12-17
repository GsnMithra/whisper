import AppKit
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// One display as Cursor sees it: where it is on the desktop and how big its screenshots are. Every coordinate
/// the model gives is a pixel in that screenshot, with the origin at the top left.
struct CursorDisplay {
    let id: CGDirectDisplayID
    /// The display in global Quartz points (origin at the top left of the main display, y grows down).
    let bounds: CGRect
    /// The screenshot size, in pixels, that the model sees.
    let imageSize: CGSize

    /// The display under the pointer (or the main display).
    static func underPointer() -> CursorDisplay {
        let pointer = CGEvent(source: nil)?.location ?? .zero
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        var id = CGMainDisplayID()
        if CGGetDisplaysWithPoint(pointer, 16, &ids, &count) == .success, count > 0 { id = ids[0] }
        return CursorDisplay(id: id)
    }

    init(id: CGDirectDisplayID) {
        self.id = id
        bounds = CGDisplayBounds(id)
        imageSize = Self.screenshotSize(for: bounds.size)
    }

    /// Screenshots are taken at the display's size in points (sharp enough for text, and coordinates match points
    /// one to one on most Macs), shrunk only to stay inside the model's image limits so the API never resizes
    /// them behind our back. Larger images would cost more tokens without making pointing more accurate.
    static func screenshotSize(for points: CGSize, maxEdge: CGFloat = 1568, maxTokens: Int = 2600) -> CGSize {
        func fits(_ w: Int, _ h: Int) -> Bool {
            let cw = Int((Double(w) / 28).rounded(.up)), ch = Int((Double(h) / 28).rounded(.up))
            return CGFloat(cw * 28) <= maxEdge && CGFloat(ch * 28) <= maxEdge && cw * ch <= maxTokens
        }
        let width = max(1, Int(points.width.rounded())), height = max(1, Int(points.height.rounded()))
        if fits(width, height) { return CGSize(width: width, height: height) }
        let aspect = Double(width) / Double(height)
        var lo = 1, hi = width
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if fits(mid, max(Int((Double(mid) / aspect).rounded()), 1)) { lo = mid } else { hi = mid }
        }
        return CGSize(width: lo, height: max(Int((Double(lo) / aspect).rounded()), 1))
    }

    /// A screenshot pixel → a global Quartz point.
    func point(_ x: Double, _ y: Double) -> CGPoint {
        let cx = min(max(x, 0), Double(imageSize.width - 1)), cy = min(max(y, 0), Double(imageSize.height - 1))
        return CGPoint(x: bounds.minX + CGFloat(cx) * bounds.width / imageSize.width,
                       y: bounds.minY + CGFloat(cy) * bounds.height / imageSize.height)
    }

    /// A global Quartz point → a screenshot pixel.
    func pixel(_ point: CGPoint) -> CGPoint {
        CGPoint(x: ((point.x - bounds.minX) * imageSize.width / bounds.width).rounded(),
                y: ((point.y - bounds.minY) * imageSize.height / bounds.height).rounded())
    }

    /// A global Quartz point → a point in the overlay window, which covers this display (origin top left).
    func local(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - bounds.minX, y: point.y - bounds.minY)
    }

    /// The screen-pixel distance `pixels` as points on the display.
    func points(_ pixels: Double) -> CGFloat { CGFloat(pixels) * bounds.width / imageSize.width }

    var screen: NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }
    }
}

/// A screenshot ready to send: JPEG bytes in base64, and the display it shows.
struct CursorScreenshot {
    let base64: String
    let display: CursorDisplay
    let mediaType = "image/jpeg"
}

enum CursorScreenError: LocalizedError {
    case noPermission, noDisplay, failed(String)
    var errorDescription: String? {
        switch self {
        case .noPermission: return "Screen Recording permission is needed"
        case .noDisplay: return "That display isn't available"
        case .failed(let message): return "Screenshot failed: \(message)"
        }
    }
}

/// Screenshots through ScreenCaptureKit. Whisper's own windows (Cursor's pointer, its drawings, the pill) are
/// left out, so the model sees the screen exactly as the user does without Cursor on it.
enum CursorScreen {
    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    @discardableResult
    static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    /// The full display at `display.imageSize`, with the user's pointer in it.
    static func capture(_ display: CursorDisplay) async throws -> CursorScreenshot {
        try await capture(display, region: nil)
    }

    /// `region` (screenshot pixels: x0, y0, x1, y1) at full detail, scaled to the usual screenshot size.
    static func zoom(_ display: CursorDisplay, region: CGRect) async throws -> CursorScreenshot {
        try await capture(display, region: region)
    }

    private static func capture(_ display: CursorDisplay, region: CGRect?) async throws -> CursorScreenshot {
        guard hasPermission else { throw CursorScreenError.noPermission }
        let started = Date()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = content.displays.first(where: { $0.displayID == display.id }) else {
            throw CursorScreenError.noDisplay
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let own = content.applications.filter { $0.processID == ownPID }
        let filter = SCContentFilter(display: scDisplay, excludingApplications: own, exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.showsCursor = region == nil
        config.capturesAudio = false
        config.colorSpaceName = CGColorSpace.sRGB
        var size = display.imageSize
        if let region {
            // The region in display points, captured at Retina detail and fitted into the usual screenshot box.
            let topLeft = display.point(region.minX, region.minY), bottomRight = display.point(region.maxX, region.maxY)
            let source = CGRect(x: topLeft.x - display.bounds.minX, y: topLeft.y - display.bounds.minY,
                                width: max(8, bottomRight.x - topLeft.x), height: max(8, bottomRight.y - topLeft.y))
            config.sourceRect = source
            let scale = min(display.imageSize.width / source.width, display.imageSize.height / source.height)
            size = CGSize(width: (source.width * scale).rounded(), height: (source.height * scale).rounded())
        }
        config.width = Int(size.width)
        config.height = Int(size.height)
        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            throw CursorScreenError.failed(error.localizedDescription)
        }
        guard let jpeg = encodeJPEG(image) else { throw CursorScreenError.failed("could not encode") }
        Log.info(String(format: "Cursor screenshot %dx%d, %d KB in %.0f ms", image.width, image.height,
                        jpeg.count / 1024, Date().timeIntervalSince(started) * 1000))
        return CursorScreenshot(base64: jpeg.base64EncodedString(), display: display)
    }

    private static func encodeJPEG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

/// What's in front when the user asks: the app and window, as words for the model.
struct CursorFocus {
    var appName: String?
    var bundleID: String?
    var windowTitle: String?
    /// Text selected in the frontmost app (never from a password field), so "draw this" can mean it.
    var selection: String?
    /// The file, project and page behind the frontmost window, when it can be told: Cursor reads them rather than
    /// guessing from pixels.
    var source: CursorReach.Source?

    static func current() -> CursorFocus {
        let context = ContextReader.capture(includeText: false)
        var focus = CursorFocus(appName: context.appName, bundleID: context.bundleID, windowTitle: context.windowTitle)
        if !context.isSecureField { focus.selection = selectedText() }
        focus.source = CursorReach.current(bundleID: context.bundleID, windowTitle: context.windowTitle)
        return focus
    }

    /// Only the selection, through Accessibility: not the rest of the document.
    private static func selectedText() -> String? {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.25)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let field = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(field, 0.25)
        var subrole: CFTypeRef?
        if AXUIElementCopyAttributeValue(field, kAXSubroleAttribute as CFString, &subrole) == .success,
           (subrole as? String) == kAXSecureTextFieldSubrole { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(field, kAXSelectedTextAttribute as CFString, &value) == .success,
              let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return String(text.prefix(4000))
    }
}
