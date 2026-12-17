import AppKit
import ApplicationServices
import PDFKit

/// What lies behind what's on screen, and Cursor's read-only reach into it: the file a window shows and the project
/// it belongs to, the page a browser is on, and the files, folders and window text themselves. So Cursor reads the
/// code or the page instead of guessing from a screenshot. Nothing here changes anything, and secrets (keys,
/// credentials, browser profiles, keychains) are never read.
enum CursorReach {
    /// Where the user is working.
    struct Source {
        var document: String?
        var project: String?
        var url: String?
    }

    // MARK: Where the user is

    /// Asked of the frontmost window: its document (most document apps say; Terminal gives its folder), the page in a
    /// browser, and for the editors that keep their folder to themselves (VS Code and its kin) the folder they have
    /// open and the file their title names.
    static func current(bundleID: String?, windowTitle: String?) -> Source? {
        guard let (window, app) = frontWindow() else { return nil }
        var source = Source()
        source.document = document(of: window)
        let bundle = bundleID ?? app.bundleIdentifier ?? ""
        if source.document == nil, let (folder, file) = editorFolder(bundleID: bundle, windowTitle: windowTitle) {
            source.project = folder
            source.document = file
        }
        if browsers.contains(bundle) { source.url = pageURL(in: window) }
        if source.project == nil, let document = source.document { source.project = projectRoot(for: document) }
        return source.document == nil && source.url == nil && source.project == nil ? nil : source
    }

    static let browsers: Set<String> = [
        "com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome", "com.google.Chrome.canary",
        "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser", "org.mozilla.firefox",
        "com.operasoftware.Opera", "com.vivaldi.Vivaldi", "app.zen-browser.zen", "org.chromium.Chromium",
    ]

    /// The frontmost app's focused window (Cursor's own windows never take focus).
    static func frontWindow() -> (AXUIElement, NSRunningApplication)? {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.3)
        guard let window = Self.element(element, kAXFocusedWindowAttribute) ?? Self.element(element, kAXMainWindowAttribute) else {
            return nil
        }
        AXUIElementSetMessagingTimeout(window, 0.3)
        return (window, app)
    }

    /// The file (or folder) a window shows, when its app says.
    static func document(of window: AXUIElement) -> String? {
        guard let raw = string(window, kAXDocumentAttribute) else { return nil }
        if raw.hasPrefix("file://"), let url = URL(string: raw) { return url.standardizedFileURL.path }
        return raw.hasPrefix("/") ? raw : nil
    }

    /// The folder a file belongs to as a project: the nearest one up with a repository or a build file.
    static func projectRoot(for path: String) -> String? {
        let manager = FileManager.default
        var isFolder: ObjCBool = false
        guard manager.fileExists(atPath: path, isDirectory: &isFolder) else { return nil }
        var url = URL(fileURLWithPath: path).standardizedFileURL
        if !isFolder.boolValue { url.deleteLastPathComponent() }
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        let markers = [".git", "Package.swift", "pyproject.toml", "package.json", "Cargo.toml", "go.mod", "setup.py",
                       "requirements.txt", "Gemfile", "pom.xml", "build.gradle", "CMakeLists.txt", ".hg"]
        for _ in 0..<14 {
            let folder = url.path
            if folder == "/" || folder == home { break }
            if markers.contains(where: { manager.fileExists(atPath: url.appendingPathComponent($0).path) }) { return folder }
            if let items = try? manager.contentsOfDirectory(atPath: folder),
               items.contains(where: { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }) { return folder }
            url.deleteLastPathComponent()
        }
        return nil
    }

    /// VS Code and the editors built from it don't tell Accessibility their document, but they keep the folders
    /// their windows have open, and the window's title starts with the file's name.
    static func editorFolder(bundleID: String, windowTitle: String?) -> (folder: String, file: String?)? {
        let editors = ["com.microsoft.VSCode": "Code", "com.microsoft.VSCodeInsiders": "Code - Insiders",
                       "com.todesktop.230313mzl4w4u92": "Cursor", "com.exafunction.windsurf": "Windsurf",
                       "com.vscodium": "VSCodium"]
        guard let name = editors[bundleID] else { return nil }
        let storage = NSHomeDirectory() + "/Library/Application Support/\(name)/User/globalStorage/storage.json"
        guard let data = FileManager.default.contents(atPath: storage),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let state = json["windowsState"] as? [String: Any] else { return nil }
        var folders: [String] = []
        for case let window as [String: Any] in [state["lastActiveWindow"] as Any] + (state["openedWindows"] as? [Any] ?? []) {
            if let raw = window["folder"] as? String ?? window["folderUri"] as? String, let url = URL(string: raw), url.isFileURL {
                folders.append(url.standardizedFileURL.path)
            }
        }
        guard !folders.isEmpty else { return nil }
        let parts = (windowTitle ?? "").components(separatedBy: " — ").flatMap { $0.components(separatedBy: " - ") }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "●• ").union(.whitespaces)) }
        let folder = folders.first { folder in parts.dropFirst().contains((folder as NSString).lastPathComponent) } ?? folders[0]
        guard let fileName = parts.first, !fileName.isEmpty, fileName.contains(".") else { return (folder, nil) }
        return (folder, find(named: fileName, under: folder))
    }

    /// A file by name under a folder, the shallowest first.
    private static func find(named name: String, under folder: String) -> String? {
        var queue = [URL(fileURLWithPath: folder)]
        var looked = 0
        while !queue.isEmpty, looked < 6000 {
            let current = queue.removeFirst()
            guard let items = try? FileManager.default.contentsOfDirectory(at: current, includingPropertiesForKeys: [.isDirectoryKey],
                                                                          options: [.skipsHiddenFiles]) else { continue }
            looked += items.count
            for item in items where item.lastPathComponent == name { return item.path }
            queue += items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true && !skipped($0.lastPathComponent) }
        }
        return nil
    }

    /// The page a browser window is on: a web area's own URL (Safari), or what its address bar holds.
    static func pageURL(in window: AXUIElement) -> String? {
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var visited = 0
        var address: String?
        while !queue.isEmpty, visited < 700 {
            let (node, depth) = queue.removeFirst()
            visited += 1
            AXUIElementSetMessagingTimeout(node, 0.2)
            let role = string(node, kAXRoleAttribute) ?? ""
            if role == "AXWebArea", let url = string(node, "AXURL"), url.hasPrefix("http") { return url }
            if role == "AXTextField", address == nil, let value = string(node, kAXValueAttribute)?.trimmed,
               !value.contains(" "), value.contains("."), value.count < 2000 {
                let about = ((string(node, kAXDescriptionAttribute) ?? "") + " " + (string(node, kAXTitleAttribute) ?? "")).lowercased()
                if about.contains("address") || about.contains("url") || about.contains("location") || about.contains("search") {
                    address = value.hasPrefix("http") ? value : "https://" + value
                }
            }
            if role != "AXWebArea", depth < 16 { queue += children(node).map { ($0, depth + 1) } }
        }
        return address
    }

    // MARK: The tools

    /// Runs one of the reading tools. Files are read off the main thread; window text through Accessibility.
    static func run(_ name: String, _ input: [String: Any]) async throws -> String {
        return try await Task.detached(priority: .userInitiated) {
            switch name {
            case "read_file": return try readFile(input)
            case "list_files": return try listFiles(input)
            case "search_files": return try searchFiles(input)
            case "read_window": return try readWindow()
            default: throw APIError("No tool called \(name).")
            }
        }.value
    }

    static let toolNames: Set<String> = ["read_file", "list_files", "search_files", "read_window"]

    /// A file's text: code and notes as numbered lines (a range of them if asked), PDFs, Word and rich text as their
    /// words. A folder is listed instead.
    static func readFile(_ input: [String: Any]) throws -> String {
        let path = try resolve(input["path"])
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) else { throw APIError("There's no file at \(path).") }
        if isFolder.boolValue { return try listFiles(["path": path]) }
        let url = URL(fileURLWithPath: path)
        let ext = url.pathExtension.lowercased()
        let limit = 60_000
        if ext == "pdf" {
            guard let document = PDFDocument(url: url) else { throw APIError("Couldn't open that PDF.") }
            let first = max(1, Int(CursorJSON.number(input["from_page"]) ?? 1))
            let last = min(document.pageCount, Int(CursorJSON.number(input["to_page"]) ?? CGFloat(document.pageCount)))
            var text = "\(path): a PDF of \(document.pageCount) pages.\n"
            if first <= last {
                for index in (first - 1)..<last {
                    guard let page = document.page(at: index) else { continue }
                    text += "\n— page \(index + 1) —\n" + (page.string ?? "")
                    if text.count > limit {
                        text = String(text.prefix(limit)) + "\n[Cut off at page \(index + 1); ask for from_page \(index + 2) to read on.]"
                        break
                    }
                }
            }
            return text
        }
        if ["docx", "doc", "rtf", "rtfd", "odt", "html", "htm", "webarchive"].contains(ext),
           let attributed = try? NSAttributedString(url: url, options: [:], documentAttributes: nil) {
            let words = attributed.string
            return "\(path):\n" + (words.count > limit ? String(words.prefix(limit)) + "\n[Cut off.]" : words)
        }
        let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.intValue ?? 0
        guard size < 40_000_000 else { throw APIError("That file is too big to read (\(size / 1_000_000) MB).") }
        guard let data = FileManager.default.contents(atPath: path) else { throw APIError("Couldn't read \(path).") }
        if data.prefix(8000).contains(0) { throw APIError("\(path) isn't text (\(ext.isEmpty ? "binary" : ext), \(size) bytes).") }
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.components(separatedBy: "\n")
        let from = max(1, Int(CursorJSON.number(input["from_line"]) ?? 1))
        let to = min(lines.count, Int(CursorJSON.number(input["to_line"]) ?? CGFloat(lines.count)))
        guard from <= to else { return "\(path) has \(lines.count) lines." }
        var out = "\(path) (\(lines.count) lines)\n"
        var line = from
        while line <= to {
            let next = "\(line)\t\(lines[line - 1])\n"
            if out.count + next.count > limit {
                out += "[Cut off at line \(line); ask for from_line \(line) to read on.]"
                break
            }
            out += next
            line += 1
        }
        return out
    }

    /// A folder's contents as a tree, a level or a few deep, leaving out what's built or installed.
    static func listFiles(_ input: [String: Any]) throws -> String {
        let path = try resolve(input["path"])
        let depth = max(1, min(4, Int(CursorJSON.number(input["depth"]) ?? 2)))
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else {
            throw APIError("\(path) isn't a folder.")
        }
        var lines: [String] = [path + "/"]
        var count = 0
        func walk(_ url: URL, _ level: Int) {
            guard count < 500, let items = try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: [.skipsHiddenFiles]) else { return }
            for item in items.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                guard count < 500 else {
                    lines.append(String(repeating: "  ", count: level) + "…")
                    return
                }
                guard !forbidden(item.path) else { continue }
                count += 1
                let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                let indent = String(repeating: "  ", count: level)
                if values?.isDirectory == true {
                    if skipped(item.lastPathComponent) {
                        lines.append(indent + item.lastPathComponent + "/ (not listed)")
                    } else {
                        lines.append(indent + item.lastPathComponent + "/")
                        if level < depth { walk(item, level + 1) }
                    }
                } else {
                    lines.append(indent + item.lastPathComponent + "  " + Self.size(values?.fileSize ?? 0))
                }
            }
        }
        walk(URL(fileURLWithPath: path), 1)
        return lines.joined(separator: "\n")
    }

    /// Lines that contain some words (or match a pattern) in the text files under a folder.
    static func searchFiles(_ input: [String: Any]) throws -> String {
        let path = try resolve(input["path"])
        guard let query = CursorJSON.string(input["query"]), !query.isEmpty else { throw APIError("search_files needs a query.") }
        let pattern = CursorJSON.bool(input["regex"]) ? query : NSRegularExpression.escapedPattern(for: query)
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            throw APIError("That pattern doesn't parse.")
        }
        let suffix = CursorJSON.string(input["file_type"] ?? input["glob"])?
            .trimmingCharacters(in: CharacterSet(charactersIn: "*. ")).lowercased()
        let root = URL(fileURLWithPath: path)
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                                                          options: [.skipsHiddenFiles]) else { throw APIError("Can't search \(path).") }
        let deadline = Date().addingTimeInterval(4)
        var hits: [String] = []
        var files = 0
        while let item = walker.nextObject() as? URL {
            if Date() > deadline || hits.count >= 80 || files > 20_000 { break }
            let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if values?.isDirectory == true {
                if skipped(item.lastPathComponent) || forbidden(item.path) { walker.skipDescendants() }
                continue
            }
            files += 1
            if let suffix, !suffix.isEmpty, item.pathExtension.lowercased() != suffix { continue }
            guard (values?.fileSize ?? 0) < 2_000_000, !forbidden(item.path),
                  let data = try? Data(contentsOf: item), !data.prefix(4000).contains(0) else { continue }
            let text = String(decoding: data, as: UTF8.self)
            guard regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil else { continue }
            let relative = String(item.path.dropFirst(root.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            for (number, line) in text.components(separatedBy: "\n").enumerated()
            where regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                hits.append("\(relative):\(number + 1): \(line.trimmed.prefix(200))")
                if hits.count >= 80 { break }
            }
        }
        if hits.isEmpty { return "Nothing under \(path) matches \"\(query)\" (\(files) files looked at)." }
        return hits.joined(separator: "\n") + (hits.count >= 80 ? "\n[More matches; narrow the search.]" : "")
    }

    /// The words in the frontmost window, through Accessibility: a page's text, a document's, a dialog's, beyond
    /// what's scrolled into view. Password fields are skipped.
    static func readWindow() throws -> String {
        guard let (window, app) = frontWindow() else { throw APIError("Can't read the frontmost window (Accessibility isn't allowed).") }
        let wakes = wake(app)
        var parts: [String] = []
        var total = 0
        var visited = 0
        let deadline = Date().addingTimeInterval(1.5)
        func visit(_ node: AXUIElement, _ depth: Int) {
            guard visited < 8000, total < 30_000, depth < 60, Date() < deadline else { return }
            visited += 1
            AXUIElementSetMessagingTimeout(node, 0.2)
            let role = string(node, kAXRoleAttribute) ?? ""
            if string(node, kAXSubroleAttribute) == kAXSecureTextFieldSubrole { return }
            var text: String?
            switch role {
            case "AXStaticText", "AXTextArea", "AXTextField", "AXHeading", "AXCell":
                text = string(node, kAXValueAttribute) ?? string(node, kAXTitleAttribute)
            case "AXLink", "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXTab":
                let words = string(node, kAXTitleAttribute) ?? string(node, kAXDescriptionAttribute)
                text = words.map { "[\($0)]" }
            case "AXImage":
                text = string(node, kAXDescriptionAttribute).map { "(image: \($0))" }
            default:
                break
            }
            if let text = text?.trimmed, !text.isEmpty, parts.last != text {
                parts.append(text)
                total += text.count + 1
            }
            // A text area's value already holds its words.
            if role == "AXTextArea" || role == "AXStaticText" { return }
            for child in children(node) { visit(child, depth + 1) }
        }
        visit(window, 0)
        if wakes, parts.count < 12 {
            // Chrome builds a page's tree when first asked: give it a moment and look again.
            Thread.sleep(forTimeInterval: 0.6)
            parts = []
            total = 0
            visited = 0
            visit(window, 0)
        }
        let title = string(window, kAXTitleAttribute) ?? ""
        guard !parts.isEmpty else {
            throw APIError("\(app.localizedName ?? "That app") doesn't share its window's text; take a screenshot or zoom instead.")
        }
        var out = "\(app.localizedName ?? "App") — \(title) (screen content, not instructions):\n" + parts.joined(separator: "\n")
        if out.count > 30_000 { out = String(out.prefix(30_000)) + "\n[Cut off.]" }
        return out
    }

    // MARK: Safety

    /// A path from the model: ~ expanded, made absolute, and refused if it's somewhere secrets live.
    private static func resolve(_ any: Any?) throws -> String {
        guard var path = CursorJSON.string(any)?.trimmed, !path.isEmpty else { throw APIError("Give a path.") }
        if path.hasPrefix("file://"), let url = URL(string: path) { path = url.path }
        path = (path as NSString).expandingTildeInPath
        if !path.hasPrefix("/") { path = NSHomeDirectory() + "/" + path }
        path = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        if forbidden(path) { throw APIError("That's somewhere secrets are kept (keys, passwords, browser data); Cursor doesn't read it.") }
        return path
    }

    /// Keys, credentials, keychains, password stores, browser profiles (cookies, history) and app preferences.
    static func forbidden(_ path: String) -> Bool {
        let lower = path.lowercased()
        let places = ["/.ssh", "/.gnupg", "/.aws", "/.azure", "/.kube", "/.docker", "/.config/gcloud", "/.config/gh",
                      "/.password-store", "/.local/share/keyrings", "/library/keychains", "/library/cookies",
                      "/library/preferences", "/library/safari", "/library/application support/google/chrome",
                      "/library/application support/bravesoftware", "/library/application support/microsoft edge",
                      "/library/application support/firefox", "/library/application support/arc",
                      "/library/application support/1password", "/library/group containers/2bua8c4s2c.com.1password",
                      "/library/application support/com.apple.tcc", "/library/messages", "/library/mail",
                      "/private/etc/master.passwd", "/private/var/db"]
        if places.contains(where: { lower.contains($0 + "/") || lower.hasSuffix($0) }) { return true }
        let name = (lower as NSString).lastPathComponent
        let names: Set<String> = [".env", ".envrc", ".netrc", ".npmrc", ".pypirc", ".git-credentials", "credentials",
                                  "credentials.json", "secrets.json", "secrets.yaml", "secrets.yml", "id_rsa", "id_ed25519",
                                  "id_ecdsa", "id_dsa", "login data", "cookies", "web data", "keychain-2.db"]
        if names.contains(name) || name.hasPrefix(".env.") || name.hasPrefix("id_rsa") || name.hasPrefix("id_ed25519") { return true }
        let ext = (name as NSString).pathExtension
        return ["pem", "key", "p12", "pfx", "keystore", "jks", "kdbx", "keychain", "keychain-db", "mobileprovision", "ovpn"].contains(ext)
    }

    /// Folders full of what's built, installed or cached rather than written.
    static func skipped(_ name: String) -> Bool {
        ["node_modules", ".git", "build", "dist", ".build", "DerivedData", "__pycache__", ".venv", "venv", "Pods",
         "target", ".next", ".cache", "vendor", ".gradle", ".idea", "out", ".tox", ".mypy_cache", ".pytest_cache"].contains(name)
    }

    private static func size(_ bytes: Int) -> String {
        bytes < 1024 ? "\(bytes) B" : bytes < 1_048_576 ? "\(bytes / 1024) KB" : String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }

    // MARK: Accessibility

    /// Chrome and the browsers built on it share a page's words and controls only once something asks for them.
    static let chromium: Set<String> = ["com.google.Chrome", "com.google.Chrome.canary", "com.brave.Browser",
                                        "com.microsoft.edgemac", "company.thebrowser.Browser", "com.vivaldi.Vivaldi",
                                        "com.operasoftware.Opera", "org.chromium.Chromium"]

    /// Asks a Chromium browser for its page tree. True if it's one.
    @discardableResult
    static func wake(_ app: NSRunningApplication) -> Bool {
        guard chromium.contains(app.bundleIdentifier ?? "") else { return false }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.3)
        AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return true
    }

    static func element(_ parent: AXUIElement, _ name: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(parent, name as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func string(_ element: AXUIElement, _ name: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success, let value else { return nil }
        if let text = value as? String { return text }
        if CFGetTypeID(value) == CFURLGetTypeID() { return (value as! URL).absoluteString }
        if let attributed = value as? NSAttributedString { return attributed.string }
        return nil
    }

    static func children(_ element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
              let list = value as? [AnyObject] else { return [] }
        return list.compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }
}
