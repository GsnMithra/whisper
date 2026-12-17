import AppKit
import CoreImage

/// A drawing saved from the board: its picture, and the steps that drew it, so it can be shown again.
struct CursorSavedDrawing: Identifiable, Hashable {
    let id: String
    let title: String
    let date: Date
    let image: URL
    let record: URL
    /// Its title, narration and labels, lowercased, for search.
    var words = ""

    /// Where "Export video" writes it: next to the picture.
    var video: URL { image.deletingPathExtension().appendingPathExtension("mp4") }

    func matches(_ query: String) -> Bool {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace)
        return terms.allSatisfy { words.contains($0) }
    }
}

/// Saved drawings. One click saves: the picture goes to Pictures/Cursor Drawings (no prompt; Pictures isn't a
/// protected folder) and the steps next to Whisper's other data, so the dashboard can list and replay them.
enum CursorLibrary {
    static var imageFolder: URL {
        // Test runs (WHISPER_DATA_DIR) keep their pictures in their scratch folder, out of your Pictures.
        if ProcessInfo.processInfo.environment["WHISPER_DATA_DIR"] != nil {
            return DataLocation.directory.appendingPathComponent("Cursor Drawings", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/Cursor Drawings", isDirectory: true)
    }

    static var recordFolder: URL { DataLocation.directory.appendingPathComponent("Drawings", isDirectory: true) }

    /// Saves a drawing and returns where its picture went.
    static func save(title: String?, steps: [[String: Any]], png: Data, date: Date = Date()) throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: imageFolder, withIntermediateDirectories: true)
        try files.createDirectory(at: recordFolder, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let name = (title?.trimmed).flatMap { $0.isEmpty ? nil : $0 } ?? "Drawing"
        let safe = String(name.map { "/:\\".contains($0) ? "-" : $0 }.prefix(60)).trimmed
        var stem = "\(safe) \(formatter.string(from: date))"
        var copy = 2
        while files.fileExists(atPath: imageFolder.appendingPathComponent("\(stem).png").path) {
            stem = "\(safe) \(formatter.string(from: date)) \(copy)"
            copy += 1
        }
        let image = imageFolder.appendingPathComponent("\(stem).png")
        try png.write(to: image, options: .atomic)
        let record: [String: Any] = [
            "title": name,
            "date": date.timeIntervalSince1970,
            "image": image.path,
            "steps": steps,
        ]
        if JSONSerialization.isValidJSONObject(record) {
            let data = try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: recordFolder.appendingPathComponent("\(stem).json"), options: .atomic)
        }
        NotificationCenter.default.post(name: .cursorDrawingsChanged, object: nil)
        return image
    }

    /// Saved drawings, newest first. Ones whose picture was deleted are left out.
    static func list() -> [CursorSavedDrawing] {
        let files = FileManager.default
        guard let names = try? files.contentsOfDirectory(at: recordFolder, includingPropertiesForKeys: nil) else { return [] }
        var drawings: [CursorSavedDrawing] = []
        for url in names where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let path = json["image"] as? String, files.fileExists(atPath: path) else { continue }
            let title = json["title"] as? String ?? "Drawing"
            drawings.append(CursorSavedDrawing(
                id: url.deletingPathExtension().lastPathComponent,
                title: title,
                date: Date(timeIntervalSince1970: (json["date"] as? Double) ?? 0),
                image: URL(fileURLWithPath: path),
                record: url,
                words: ([title] + words(in: json["steps"] ?? [])).joined(separator: " ").lowercased()))
        }
        return drawings.sorted { $0.date > $1.date }
    }

    /// What a drawing says and labels: its narration, titles and the words written on it.
    static func words(in value: Any) -> [String] {
        let keys: Set<String> = ["say", "title", "text", "label", "labels", "x_label", "y_label"]
        var found: [String] = []
        func walk(_ value: Any, keep: Bool) {
            if let text = value as? String {
                if keep { found.append(text) }
            } else if let list = value as? [Any] {
                list.forEach { walk($0, keep: keep) }
            } else if let object = value as? [String: Any] {
                for (key, inner) in object { walk(inner, keep: keys.contains(key)) }
            }
        }
        walk(value, keep: false)
        return found
    }

    /// The steps that drew it, to play it again.
    static func steps(of drawing: CursorSavedDrawing) -> [[String: Any]] {
        guard let data = try? Data(contentsOf: drawing.record),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return json["steps"] as? [[String: Any]] ?? []
    }

    /// Moves a saved drawing's picture and steps to the Trash.
    static func delete(_ drawing: CursorSavedDrawing) {
        try? FileManager.default.trashItem(at: drawing.image, resultingItemURL: nil)
        if FileManager.default.fileExists(atPath: drawing.video.path) {
            try? FileManager.default.trashItem(at: drawing.video, resultingItemURL: nil)
        }
        try? FileManager.default.trashItem(at: drawing.record, resultingItemURL: nil)
        NotificationCenter.default.post(name: .cursorDrawingsChanged, object: nil)
    }
}

extension Notification.Name {
    static let cursorDrawingsChanged = Notification.Name("local.whisper.cursor.drawingsChanged")
    /// Show a saved drawing again: the object is its record's URL.
    static let cursorShowDrawing = Notification.Name("local.whisper.cursor.showDrawing")
}

/// Saved drawings on printable pages, two to a row: a cheat sheet of pictures. Drawings saved in dark mode are
/// turned light, so the sheet prints.
enum CursorCheatSheet {
    enum Failure: Error { case cantWrite, nothingToShow }

    static func make(images: [URL], to url: URL) throws {
        let pictures = images.compactMap(lightImage)
        guard !pictures.isEmpty else { throw Failure.nothingToShow }
        var page = CGRect(x: 0, y: 0, width: 612, height: 792) // US Letter, portrait
        guard let pdf = CGContext(url as CFURL, mediaBox: &page, nil) else { throw Failure.cantWrite }
        let margin: CGFloat = 30, gap: CGFloat = 14, columns = 2
        let cell = (page.width - 2 * margin - gap * CGFloat(columns - 1)) / CGFloat(columns)
        var top = margin
        var open = false
        for row in stride(from: 0, to: pictures.count, by: columns) {
            let images = pictures[row..<min(row + columns, pictures.count)]
            let height = images.map { cell * CGFloat($0.height) / CGFloat(max(1, $0.width)) }.max() ?? 0
            if open, top + height > page.height - margin {
                pdf.endPDFPage()
                open = false
            }
            if !open {
                pdf.beginPDFPage(nil)
                open = true
                top = margin
            }
            for (index, image) in images.enumerated() {
                let h = cell * CGFloat(image.height) / CGFloat(max(1, image.width))
                pdf.interpolationQuality = .high
                // PDF pages count up from the bottom.
                pdf.draw(image, in: CGRect(x: margin + CGFloat(index) * (cell + gap), y: page.height - top - h, width: cell, height: h))
            }
            top += height + gap
        }
        if open { pdf.endPDFPage() }
        pdf.closePDF()
    }

    /// The picture, inverted if it was saved dark (Hairline's dark board inverts to nearly its light one).
    private static func lightImage(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        guard brightness(of: image) < 0.42 else { return image }
        // Inverted as stored (sRGB), not in linear light, where the ink would come out mid-grey.
        let context = CIContext(options: [.workingColorSpace: NSNull()])
        let inverted = CIImage(cgImage: image).applyingFilter("CIColorInvert")
        return context.createCGImage(inverted, from: inverted.extent, format: .RGBA8,
                                     colorSpace: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!) ?? image
    }

    /// The mean brightness of what's painted (transparent corners left out), 0 to 1.
    private static func brightness(of image: CGImage) -> CGFloat {
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 1 }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        var sum: CGFloat = 0, weight: CGFloat = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = CGFloat(pixels[index + 3]) / 255
            guard alpha > 0.5 else { continue }
            sum += (CGFloat(pixels[index]) + CGFloat(pixels[index + 1]) + CGFloat(pixels[index + 2])) / (3 * 255 * alpha)
            weight += 1
        }
        return weight > 0 ? sum / weight : 1
    }
}
