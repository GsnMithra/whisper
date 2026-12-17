import Foundation

/// Cursor talking to Claude: the Messages API, streamed, with Claude's computer toolset and Cursor's own tools.
/// The conversation is kept exactly as Claude wrote it (thinking blocks included) and only ever appended to,
/// so the prompt cache and Claude's own reasoning carry over from one request to the next.
@MainActor
final class CursorClaude: CursorModel {
    let provider = CursorProvider.anthropic
    let modelName: String
    private(set) var imageCount = 0
    private let apiKey: String
    private let effort: String
    private let fast: Bool
    private let canAct: Bool
    private let system: String
    private let custom: [[String: Any]]
    private let computer: Bool
    private var web = CursorTools.web
    /// The reply paused partway (a long server-side search); it's asked to carry on.
    private var paused = false
    private var messages: [[String: Any]] = []
    private var pending: [CursorCall] = []

    private static let url = URL(string: "https://api.anthropic.com/v1/messages")!

    convenience init(apiKey: String, model: String, effort: CursorEffort, fast: Bool, canAct: Bool, speaks: Bool) {
        self.init(apiKey: apiKey, model: model, effort: effort, fast: fast, system: CursorPrompt.system(canAct: canAct, speaks: speaks),
                  tools: CursorTools.custom(canAct: canAct), computer: true, canAct: canAct)
    }

    /// Any instructions and tools (a helper Cursor's: no computer toolset), with Anthropic's web search and fetch.
    init(apiKey: String, model: String, effort: CursorEffort, fast: Bool, system: String, tools: [[String: Any]],
         computer: Bool, canAct: Bool) {
        self.apiKey = apiKey
        modelName = model
        self.effort = effort.rawValue
        self.fast = fast
        self.canAct = canAct
        self.system = system
        custom = tools
        self.computer = computer
    }

    func send(user text: String, screenshot: CursorScreenshot?, onEvent: @escaping (CursorEvent) -> Void) async throws -> CursorStop {
        // Calls left unanswered (the user spoke over Cursor) get closed off first, as the API requires.
        var content = pending.map { resultBlock(CursorResult(call: $0, text: "Interrupted: the user spoke again.", isError: true)) }
        pending = []
        if let screenshot {
            content.append(imageBlock(screenshot))
            imageCount += 1
        }
        content.append(["type": "text", "text": text])
        appendUser(content)
        return try await stream(onEvent: onEvent)
    }

    func send(results: [CursorResult], onEvent: @escaping (CursorEvent) -> Void) async throws -> CursorStop {
        let answered = Set(results.map(\.call.id))
        var content = results.map(resultBlock)
        content += pending.filter { !answered.contains($0.id) }.map {
            resultBlock(CursorResult(call: $0, text: "Not executed.", isError: true))
        }
        pending = []
        appendUser(content)
        return try await stream(onEvent: onEvent)
    }

    // MARK: Request

    private func appendUser(_ content: [[String: Any]]) {
        // A reply that never finished (cancelled, dropped) isn't kept, so two user turns can meet: merge them.
        if var last = messages.last, last["role"] as? String == "user", var blocks = last["content"] as? [[String: Any]] {
            blocks += content
            last["content"] = blocks
            messages[messages.count - 1] = last
        } else {
            messages.append(["role": "user", "content": content])
        }
    }

    private func body() -> [String: Any] {
        var toolset: [String: Any] = ["type": "computer_toolset_20260801"]
        if !canAct {
            toolset["configs"] = Dictionary(uniqueKeysWithValues: CursorTools.actingMembers.map { ($0, ["enabled": false]) })
        }
        var body: [String: Any] = [
            "model": modelName,
            "max_tokens": 16000,
            "stream": true,
            // Instructions and tools never change within a conversation: cache them, and the history after them.
            "system": [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]]],
            "tools": (computer ? [toolset] : []) + custom + (web ? Self.webTools : []),
            "messages": messages,
            "output_config": ["effort": effort],
            "cache_control": ["type": "ephemeral"],
        ]
        if fast && modelName.hasPrefix("claude-opus-5-5") { body["speed"] = "fast" }
        if Anthropic.supportsServerFallback(modelName) { body["fallbacks"] = "default" }
        return body
    }

    /// Anthropic's own web search and fetch, run on its side: results come back inside the reply.
    private static let webTools: [[String: Any]] = [
        ["type": "web_search_20260318", "name": "web_search", "max_uses": 8],
        ["type": "web_fetch_20260318", "name": "web_fetch", "max_uses": 8],
    ]

    private func stream(onEvent: @escaping (CursorEvent) -> Void) async throws -> CursorStop {
        var body = body()
        var attempt = 0
        var resumes = 0
        while true {
            attempt += 1
            do {
                let stop = try await streamOnce(body: body, onEvent: onEvent)
                if paused, resumes < 4 {
                    // A long search paused the reply: send it back as it stands and it carries on.
                    resumes += 1
                    body["messages"] = messages
                    continue
                }
                return stop
            } catch let error as HTTPError where resumes > 0 && error.status == 400 {
                // It wouldn't carry on: what it has said stands.
                Log.error("Cursor: Claude couldn't resume a paused reply (\(error.message))")
                paused = false
                return .done
            } catch let error as HTTPError {
                if error.status == 400, web, error.message.contains("web_") {
                    Log.error("Cursor: Claude turned down web search (\(error.message)); going on without it")
                    web = false
                    CursorTools.web = false
                    body = self.body()
                } else if error.status == 429, body["speed"] != nil {
                    Log.error("Cursor: Claude fast mode is rate limited; retrying at standard speed")
                    body.removeValue(forKey: "speed")
                } else if error.status == 400, attempt == 1, body["fallbacks"] != nil || body["speed"] != nil {
                    Log.error("Cursor: Claude rejected the request (\(error.message)); retrying without extras")
                    body.removeValue(forKey: "fallbacks")
                    body.removeValue(forKey: "speed")
                } else if [500, 502, 503, 504, 529].contains(error.status), attempt <= 2 {
                    try await Task.sleep(nanoseconds: UInt64(attempt) * 700_000_000)
                } else {
                    throw error
                }
            }
        }
    }

    /// One streamed request. Text is handed over as it arrives and each tool call as soon as its block closes,
    /// so Cursor starts talking and acting long before the reply is finished.
    private func streamOnce(body: [String: Any], onEvent: @escaping (CursorEvent) -> Void) async throws -> CursorStop {
        var request = URLRequest(url: Self.url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(Anthropic.versionHeader, forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        if body["fallbacks"] != nil { request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta") }
        // Sorted keys keep every request byte-identical where it repeats, so the prompt cache keeps hitting.
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

        let started = Date()
        let (bytes, response) = try await HTTP.session.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > 200_000 { break }
            }
            throw HTTPError(status: status, message: HTTP.errorMessage(data, status: status, provider: "Anthropic"))
        }

        var blocks: [Int: [String: Any]] = [:]
        var order: [Int] = []
        var texts: [Int: String] = [:], inputs: [Int: String] = [:], thoughts: [Int: String] = [:], signatures: [Int: String] = [:]
        var calls: [CursorCall] = []
        var streams: [Int: CursorStepStream] = [:]
        var stopReason = ""
        var finished = false
        var firstText: TimeInterval?
        var cacheRead = 0, cacheWrite = 0, inputTokens = 0, outputTokens = 0

        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let data = payload.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = event["type"] as? String else { continue }
            switch type {
            case "message_start":
                let usage = (event["message"] as? [String: Any])?["usage"] as? [String: Any]
                cacheRead = usage?["cache_read_input_tokens"] as? Int ?? 0
                cacheWrite = usage?["cache_creation_input_tokens"] as? Int ?? 0
                inputTokens = usage?["input_tokens"] as? Int ?? 0
            case "content_block_start":
                guard let index = event["index"] as? Int, let block = event["content_block"] as? [String: Any] else { break }
                blocks[index] = block
                order.append(index)
                if block["type"] as? String == "tool_use", block["name"] as? String == "draw" { streams[index] = CursorStepStream() }
            case "content_block_delta":
                guard let index = event["index"] as? Int, let delta = event["delta"] as? [String: Any] else { break }
                switch delta["type"] as? String {
                case "text_delta":
                    let text = delta["text"] as? String ?? ""
                    texts[index, default: ""] += text
                    if firstText == nil { firstText = Date().timeIntervalSince(started) }
                    onEvent(.text(text))
                case "input_json_delta":
                    let partial = delta["partial_json"] as? String ?? ""
                    inputs[index, default: ""] += partial
                    if var stream = streams[index], let id = blocks[index]?["id"] as? String {
                        let steps = stream.feed(partial)
                        streams[index] = stream
                        for (offset, step) in steps.enumerated() {
                            onEvent(.drawStep(callID: id, index: stream.count - steps.count + offset, step: step))
                        }
                    }
                case "citations_delta":
                    if let citation = delta["citation"], var block = blocks[index] {
                        block["citations"] = (block["citations"] as? [Any] ?? []) + [citation]
                        blocks[index] = block
                    }
                case "thinking_delta":
                    thoughts[index, default: ""] += delta["thinking"] as? String ?? ""
                case "signature_delta":
                    signatures[index, default: ""] += delta["signature"] as? String ?? ""
                default:
                    break
                }
            case "content_block_stop":
                guard let index = event["index"] as? Int, var block = blocks[index] else { break }
                switch block["type"] as? String {
                case "text":
                    block["text"] = texts[index] ?? block["text"] ?? ""
                case "thinking":
                    if let thought = thoughts[index] { block["thinking"] = thought }
                    if let signature = signatures[index] { block["signature"] = signature }
                case "server_tool_use":
                    if let raw = inputs[index], !raw.isEmpty,
                       let input = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] {
                        block["input"] = input
                    }
                case "tool_use":
                    let raw = inputs[index] ?? ""
                    let input = raw.isEmpty ? [:] : (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] ?? [:]
                    block["input"] = input
                    let call = CursorCall(id: block["id"] as? String ?? UUID().uuidString, name: block["name"] as? String ?? "",
                                        input: input, toolset: block["toolset_name"] as? String)
                    calls.append(call)
                    onEvent(.call(call))
                default:
                    break
                }
                blocks[index] = block
            case "message_delta":
                if let delta = event["delta"] as? [String: Any], let reason = delta["stop_reason"] as? String { stopReason = reason }
                if let usage = event["usage"] as? [String: Any] { outputTokens = usage["output_tokens"] as? Int ?? outputTokens }
            case "message_stop":
                finished = true
            case "error":
                let error = event["error"] as? [String: Any]
                let kind = error?["type"] as? String ?? ""
                throw HTTPError(status: kind == "overloaded_error" ? 529 : 500,
                                message: "Anthropic error: \(error?["message"] as? String ?? kind)")
            default:
                break
            }
            if finished { break }
        }
        guard finished else { throw APIError("The connection to Claude dropped") }

        let content = order.compactMap { blocks[$0] }
        paused = stopReason == "pause_turn" && !content.isEmpty && calls.isEmpty
        // Kept exactly as written and only appended to (a resumed reply follows as its own turn, which the API joins).
        if !content.isEmpty, stopReason != "refusal" { messages.append(["role": "assistant", "content": content]) }
        pending = stopReason == "refusal" ? [] : calls

        let total = Date().timeIntervalSince(started)
        Log.info(String(format: "Cursor: %@ %.2fs%@, %d in (+%d cached, %d written), %d out, %d calls, stop %@",
                        modelName, total, firstText.map { String(format: " (talking at %.2fs)", $0) } ?? "",
                        inputTokens, cacheRead, cacheWrite, outputTokens, calls.count, stopReason))

        switch stopReason {
        case "tool_use": return .toolUse
        case "refusal": return .refusal
        case "max_tokens": return calls.isEmpty ? .cutOff : .toolUse
        default: return calls.isEmpty ? .done : .toolUse
        }
    }

    // MARK: Blocks

    private func imageBlock(_ shot: CursorScreenshot) -> [String: Any] {
        ["type": "image", "source": ["type": "base64", "media_type": shot.mediaType, "data": shot.base64]]
    }

    private func resultBlock(_ result: CursorResult) -> [String: Any] {
        var block: [String: Any] = ["type": "tool_result", "tool_use_id": result.call.id]
        if let toolset = result.call.toolset { block["toolset_name"] = toolset }
        var content: [[String: Any]] = []
        if !result.text.isEmpty { content.append(["type": "text", "text": result.text]) }
        if let image = result.image {
            content.append(imageBlock(image))
            imageCount += 1
        }
        block["content"] = content.isEmpty ? [["type": "text", "text": "OK"]] : content
        if result.isError { block["is_error"] = true }
        return block
    }
}
