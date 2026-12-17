import AppKit
import EventKit
import Foundation

// The fast paths: getting things done on the Mac without moving a mouse. Opening any installed app by name,
// URLs and URL schemes, AppleScript for scriptable apps, and the calendar and reminders through EventKit.

enum CursorApps {
    // MARK: Open

    static func open(app: String?, url: String?, file: String?) async throws -> String {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let appURL = try app.map { name -> URL in
            guard let found = find(app: name) else { throw APIError("No app called \(name) is installed.") }
            return found
        }

        if let url, !url.isEmpty {
            guard let target = URL(string: url) ?? url.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init) else {
                throw APIError("That isn't a valid URL.")
            }
            if let appURL {
                _ = try await NSWorkspace.shared.open([target], withApplicationAt: appURL, configuration: configuration)
            } else {
                guard NSWorkspace.shared.urlForApplication(toOpen: target) != nil else {
                    throw APIError("No app on this Mac opens \(target.scheme ?? "that") links.")
                }
                _ = try await NSWorkspace.shared.open(target, configuration: configuration)
            }
            return "Opened \(url)."
        }

        if let file, !file.isEmpty {
            let path = (file as NSString).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: path) else { throw APIError("There's no file at \(file).") }
            let target = URL(fileURLWithPath: path)
            if let appURL {
                _ = try await NSWorkspace.shared.open([target], withApplicationAt: appURL, configuration: configuration)
            } else {
                _ = try await NSWorkspace.shared.open(target, configuration: configuration)
            }
            return "Opened \(target.lastPathComponent)."
        }

        guard let appURL else { throw APIError("Say which app, URL or file to open.") }
        let name = appURL.deletingPathExtension().lastPathComponent
        let wasRunning = NSWorkspace.shared.runningApplications.contains { $0.bundleURL == appURL }
        _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
        return wasRunning ? "Switched to \(name)." : "Launched \(name)."
    }

    /// Finds an installed app by name or bundle identifier, forgiving about case, spacing and version suffixes
    /// ("premiere" finds "Adobe Premiere Pro 2026").
    static func find(app query: String) -> URL? {
        let query = query.trimmed
        guard !query.isEmpty else { return nil }
        if query.contains("."), !query.contains(" "), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: query) {
            return url
        }
        let wanted = normalize(query.replacingOccurrences(of: ".app", with: ""))
        if let running = NSWorkspace.shared.runningApplications.first(where: { normalize($0.localizedName ?? "") == wanted }),
           let url = running.bundleURL {
            return url
        }
        let candidates = installedApps()
        func name(_ url: URL) -> String { normalize(url.deletingPathExtension().lastPathComponent) }
        if let exact = candidates.first(where: { name($0) == wanted }) { return exact }
        if let prefix = candidates.filter({ name($0).hasPrefix(wanted) }).min(by: { name($0).count < name($1).count }) { return prefix }
        if let contains = candidates.filter({ name($0).contains(wanted) }).min(by: { name($0).count < name($1).count }) { return contains }
        return spotlight(query)
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Apps in the usual folders, one level of subfolders deep (Adobe and others nest theirs).
    private static func installedApps() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let folders = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
                       "\(home)/Applications", "/System/Library/CoreServices", "/Applications/Setapp"]
        var apps: [URL] = []
        let manager = FileManager.default
        for folder in folders {
            guard let entries = try? manager.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil,
                                                                 options: [.skipsHiddenFiles]) else { continue }
            for entry in entries {
                if entry.pathExtension == "app" {
                    apps.append(entry)
                } else if (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
                          let nested = try? manager.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    apps += nested.filter { $0.pathExtension == "app" }
                }
            }
        }
        return apps
    }

    /// Last resort: ask Spotlight for an app with that name anywhere on disk.
    private static func spotlight(_ name: String) -> URL? {
        let escaped = name.replacingOccurrences(of: "\"", with: "")
        let output = run("/usr/bin/mdfind", ["kMDItemContentType == 'com.apple.application-bundle' && kMDItemDisplayName == '*\(escaped)*'cd"],
                         timeout: 3)
        return output?.split(separator: "\n").first.map { URL(fileURLWithPath: String($0)) }
    }

    // MARK: AppleScript

    static func appleScript(_ script: String) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-"]
            let input = Pipe(), output = Pipe(), errors = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            input.fileHandleForWriting.write(Data(script.utf8))
            try? input.fileHandleForWriting.close()
            let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: timeout)
            let result = output.fileHandleForReading.readDataToEndOfFile()
            let problem = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            timeout.cancel()
            let text = String(decoding: result, as: UTF8.self).trimmed
            guard process.terminationStatus == 0 else {
                let message = String(decoding: problem, as: UTF8.self).trimmed
                if process.terminationReason == .uncaughtSignal { throw APIError("The script took longer than 30 seconds and was stopped.") }
                if message.contains("-1743") || message.contains("Not authorized") {
                    throw APIError("macOS hasn't allowed Whisper to control that app. The user can allow it in System Settings > Privacy & Security > Automation.")
                }
                throw APIError(message.isEmpty ? "The script failed." : String(message.prefix(1200)))
            }
            return text.isEmpty ? "Done (no result)." : String(text.prefix(4000))
        }.value
    }

    /// Runs a command and returns what it printed, or nil if it failed or took too long.
    static func run(_ path: String, _ arguments: [String], timeout: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        deadline.cancel()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self).trimmed
    }
}

// MARK: - Calendar and reminders

enum CursorCalendar {
    private static let store = EKEventStore()

    static func handle(_ input: [String: Any]) async throws -> String {
        let action = CursorJSON.string(input["action"])?.lowercased() ?? "events"
        switch action {
        case "events", "list", "list_events":
            try await access(.event)
            return events(from: date(input["start"]), to: date(input["end"]))
        case "add_event", "create_event":
            try await access(.event)
            return try addEvent(input)
        case "reminders", "list_reminders":
            try await access(.reminder)
            return await reminders()
        case "add_reminder", "create_reminder":
            try await access(.reminder)
            return try addReminder(input)
        default:
            throw APIError("Unknown calendar action \(action).")
        }
    }

    private static func access(_ type: EKEntityType) async throws {
        let status = EKEventStore.authorizationStatus(for: type)
        if status == .fullAccess { return }
        if status == .writeOnly && type == .event { return }
        let granted = type == .event ? try await store.requestFullAccessToEvents() : try await store.requestFullAccessToReminders()
        guard granted else {
            throw APIError("Whisper isn't allowed to use \(type == .event ? "Calendars" : "Reminders"). The user can allow it in System Settings > Privacy & Security.")
        }
    }

    private static func events(from start: Date?, to end: Date?) -> String {
        let calendar = Calendar.current
        let from = start ?? calendar.startOfDay(for: Date())
        let to = end ?? calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: from)) ?? from.addingTimeInterval(86400)
        let found = store.events(matching: store.predicateForEvents(withStart: from, end: to, calendars: nil))
            .sorted { $0.startDate < $1.startDate }
        guard !found.isEmpty else { return "No events between \(describe(from)) and \(describe(to))." }
        let lines = found.prefix(40).map { event -> String in
            var line = event.isAllDay ? "\(dayString(event.startDate)), all day: " : "\(describe(event.startDate))–\(timeString(event.endDate)): "
            line += event.title ?? "Untitled"
            if let location = event.location, !location.isEmpty { line += " at \(location)" }
            line += " (\(event.calendar.title))"
            return line
        }
        return lines.joined(separator: "\n") + (found.count > 40 ? "\n…and \(found.count - 40) more." : "")
    }

    private static func addEvent(_ input: [String: Any]) throws -> String {
        guard let title = CursorJSON.string(input["title"]) else { throw APIError("An event needs a title.") }
        guard let start = date(input["start"]) else { throw APIError("An event needs a start time.") }
        let allDay = CursorJSON.bool(input["all_day"])
        let event = EKEvent(eventStore: store)
        event.title = title
        event.startDate = start
        event.endDate = date(input["end"]) ?? start.addingTimeInterval(allDay ? 86400 : 3600)
        event.isAllDay = allDay
        event.location = CursorJSON.string(input["location"])
        event.notes = CursorJSON.string(input["notes"])
        let named = CursorJSON.string(input["calendar"]).flatMap { name in
            store.calendars(for: .event).first { $0.title.caseInsensitiveCompare(name) == .orderedSame && $0.allowsContentModifications }
        }
        guard let target = named ?? store.defaultCalendarForNewEvents else { throw APIError("There's no calendar to add events to.") }
        event.calendar = target
        try store.save(event, span: .thisEvent, commit: true)
        return "Added \"\(title)\" on \(allDay ? dayString(start) : describe(start)) to \(target.title)."
    }

    private static func reminders() async -> String {
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        let found: [EKReminder] = await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { continuation.resume(returning: $0 ?? []) }
        }
        guard !found.isEmpty else { return "No open reminders." }
        let calendar = Calendar.current
        let lines = found.prefix(40).map { reminder -> String in
            var line = reminder.title ?? "Untitled"
            if let components = reminder.dueDateComponents, let due = calendar.date(from: components) { line += ", due \(describe(due))" }
            return line + " (\(reminder.calendar.title))"
        }
        return lines.joined(separator: "\n")
    }

    private static func addReminder(_ input: [String: Any]) throws -> String {
        guard let title = CursorJSON.string(input["title"]) else { throw APIError("A reminder needs a title.") }
        let reminder = EKReminder(eventStore: store)
        reminder.title = title
        reminder.notes = CursorJSON.string(input["notes"])
        let named = CursorJSON.string(input["calendar"]).flatMap { name in
            store.calendars(for: .reminder).first { $0.title.caseInsensitiveCompare(name) == .orderedSame }
        }
        guard let list = named ?? store.defaultCalendarForNewReminders() else { throw APIError("There's no reminders list to add to.") }
        reminder.calendar = list
        var detail = ""
        if let due = date(input["due"]) ?? date(input["start"]) {
            reminder.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: due)
            reminder.addAlarm(EKAlarm(absoluteDate: due))
            detail = ", due \(describe(due))"
        }
        try store.save(reminder, commit: true)
        return "Added reminder \"\(title)\"\(detail) to \(list.title)."
    }

    // MARK: Dates

    static func date(_ any: Any?) -> Date? {
        guard let text = CursorJSON.string(any) else { return nil }
        let iso = ISO8601DateFormatter()
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds]] {
            iso.formatOptions = options
            if let date = iso.date(from: text) { return date }
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    private static func describe(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE d MMM, HH:mm"
        return formatter.string(from: date)
    }

    private static func dayString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE d MMM"
        return formatter.string(from: date)
    }

    private static func timeString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}
