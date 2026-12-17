import Foundation

/// Cursor talking to an OpenAI model: the Responses API, streamed, with the same tools as plain functions. Nothing
/// is stored on OpenAI's side (store: false); the encrypted reasoning comes back with each reply and is sent
/// along with the next, so the model keeps its train of thought across tool calls.
@MainActor
final class CursorOpenAI: CursorModel {
    let provider = CursorProvider.openai
    let modelName: String
    private(set) var imageCount = 0
    private let apiKey: String
    private let effort: String
    private let system: String
    private var tools: [[String: Any]]
    private var input: [[String: Any]] = []
    private var pending: [CursorCall] = []

    private static let url = URL(string: "https://api.openai.com/v1/responses")!

    convenience init(apiKey: String, model: String, effort: CursorEffort, canAct: Bool, speaks: Bool) {
        self.init(apiKey: apiKey, model: model, effort: effort, system: CursorPrompt.system(canAct: canAct, speaks: speaks),
                  tools: CursorTools.computerFunctions(canAct: canAct) + CursorTools.custom(canAct: canAct))
    }

    /// Any instructions and tools (a helper Cursor's), with OpenAI's own web search beside them.
    init(apiKey: String, model: String, effort: CursorEffort, system: String, tools custom: [[String: Any]]) {
        self.apiKey = apiKey
        modelName = model
        self.effort = effort.rawValue
        self.system = system
        tools = custom.map { tool in
            ["type": "function", "name": tool["name"] ?? "", "description": tool["description"] ?? "",
             "parameters": tool["input_schema"] ?? [:], "strict": false]
        }
        if CursorTools.web { tools.append(["type": "web_search"]) }
    }

    func send(user text: String, screenshot: CursorScreenshot?, onEvent: @escaping (CursorEvent) -> Void) async throws -> CursorStop {
        for call in pending {
            input.append(["type": "function_call_output", "call_id": call.id, "output": "Interrupted: the user spoke again."])
        }
        pending = []
        var content: [[String: Any]] = []
        if let screenshot {
            content.append(image(screenshot))
            imageCount += 1
        }
        content.append(["type": "input_text", "text": text])
        input.append(["role": "user", "content": content])
        return try await stream(onEvent: onEvent)
    }

    func send(results: [CursorResult], onEvent: @escaping (CursorEvent) -> Void) async throws -> CursorStop {
        var images: [[String: Any]] = []
        let answered = Set(results.map(\.call.id))
        for result in results {
            var output = result.isError ? "Error: \(result.text)" : (result.text.isEmpty ? "OK" : result.text)
            if let shot = result.image {
                output += " (Screenshot attached below.)"
                images.append(image(shot))
                imageCount += 1
            }
            input.append(["type": "function_call_output", "call_id": result.call.id, "output": output])
        }
        for call in pending where !answered.contains(call.id) {
            input.append(["type": "function_call_output", "call_id": call.id, "output": "Not executed."])
        }
        pending = []
        // Function outputs carry text only, so screenshots follow as a user message.
        if !images.isEmpty {
            input.append(["role": "user", "content": images + [["type": "input_text", "text": "The screen after those actions."]]])
        }
        return try await stream(onEvent: onEvent)
    }

    private func image(_ shot: CursorScreenshot) -> [String: Any] {
        ["type": "input_image", "image_url": "data:\(shot.mediaType);base64,\(shot.base64)"]
    }

    private func stream(onEvent: @escaping (CursorEvent) -> Void) async throws -> CursorStop {
        var attempt = 0
        while true {
            attempt += 1
            do {
                return try await streamOnce(onEvent: onEvent)
            } catch let error as HTTPError where [500, 502, 503, 504].contains(error.status) && attempt <= 2 {
                try await Task.sleep(nanoseconds: UInt64(attempt) * 700_000_000)
            } catch let error as HTTPError where error.status == 400 && error.message.contains("web_search")
                && tools.contains(where: { $0["type"] as? String == "web_search" }) {
                Log.error("Cursor: OpenAI turned down web search (\(error.message)); going on without it")
                tools.removeAll { $0["type"] as? String == "web_search" }
                CursorTools.web = false
            }
        }
    }

    private func streamOnce(onEvent: @escaping (CursorEvent) -> Void) async throws -> CursorStop {
        let body: [String: Any] = [
            "model": modelName,
            "instructions": system,
            "input": input,
            "tools": tools,
            "stream": true,
            "store": false,
            "include": ["reasoning.encrypted_content"],
            "reasoning": ["effort": effort],
            "parallel_tool_calls": true,
            "max_output_tokens": 16000,
            "prompt_cache_key": "whisper-cursor",
        ]
        var request = URLRequest(url: Self.url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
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
            throw HTTPError(status: status, message: HTTP.errorMessage(data, status: status, provider: "OpenAI"))
        }

        var calls: [CursorCall] = []
        var streams: [String: (callID: String, stream: CursorStepStream)] = [:]
        var output: [[String: Any]]?
        var incomplete = false
        var cached = 0
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let data = payload.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = event["type"] as? String else { continue }
            switch type {
            case "response.output_text.delta":
                onEvent(.text(event["delta"] as? String ?? ""))
            case "response.output_item.added":
                if let item = event["item"] as? [String: Any], item["type"] as? String == "function_call",
                   item["name"] as? String == "draw", let itemID = item["id"] as? String, let callID = item["call_id"] as? String {
                    streams[itemID] = (callID, CursorStepStream())
                }
            case "response.function_call_arguments.delta":
                guard let itemID = event["item_id"] as? String, var entry = streams[itemID] else { break }
                let steps = entry.stream.feed(event["delta"] as? String ?? "")
                streams[itemID] = entry
                for (offset, step) in steps.enumerated() {
                    onEvent(.drawStep(callID: entry.callID, index: entry.stream.count - steps.count + offset, step: step))
                }
            case "response.output_item.done":
                guard let item = event["item"] as? [String: Any], item["type"] as? String == "function_call" else { break }
                let arguments = item["arguments"] as? String ?? ""
                let parsed = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] ?? [:]
                let call = CursorCall(id: item["call_id"] as? String ?? UUID().uuidString, name: item["name"] as? String ?? "",
                                    input: parsed, toolset: nil)
                calls.append(call)
                onEvent(.call(call))
            case "response.completed", "response.incomplete":
                let response = event["response"] as? [String: Any]
                output = response?["output"] as? [[String: Any]] ?? []
                incomplete = type == "response.incomplete"
                let usage = response?["usage"] as? [String: Any]
                cached = (usage?["input_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int ?? 0
            case "response.failed", "error":
                let error = (event["response"] as? [String: Any])?["error"] as? [String: Any] ?? event["error"] as? [String: Any] ?? event
                throw HTTPError(status: 500, message: "OpenAI error: \(error["message"] as? String ?? "the request failed")")
            default:
                break
            }
            if output != nil { break }
        }
        guard let output else { throw APIError("The connection to OpenAI dropped") }

        input += output
        pending = calls
        Log.info(String(format: "Cursor: %@ %.2fs, %d cached, %d calls%@", modelName, Date().timeIntervalSince(started),
                        cached, calls.count, incomplete ? ", cut off" : ""))
        if !calls.isEmpty { return .toolUse }
        return incomplete ? .cutOff : .done
    }
}
