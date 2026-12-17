import Foundation

// MARK: - HTTP helpers

enum HTTP {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 90
        config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config)
    }()

    static func json(_ request: URLRequest, provider: String) async throws -> [String: Any] {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw HTTPError(status: status, message: errorMessage(data, status: status, provider: provider))
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError("\(provider) returned an unexpected response")
        }
        return object
    }

    static func status(_ request: URLRequest, provider: String) async throws -> (Int, String) {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (status, errorMessage(data, status: status, provider: provider))
    }

    /// Opens the TLS connection while the user is still talking so the real request starts faster.
    static func preconnect(_ host: String) {
        guard let url = URL(string: "https://\(host)/") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 10
        session.dataTask(with: request).resume()
    }

    static func errorMessage(_ data: Data, status: Int, provider: String) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = object["error"] as? [String: Any], let message = error["message"] as? String {
                return "\(provider) error \(status): \(message)"
            }
            if let message = object["message"] as? String { return "\(provider) error \(status): \(message)" }
        }
        return "\(provider) error \(status)"
    }
}

struct MultipartForm {
    private let boundary = "WhisperBoundary-\(UUID().uuidString)"
    private var body = Data()

    var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    mutating func addField(_ name: String, _ value: String) {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
    }

    mutating func addFile(_ name: String, filename: String, mimeType: String, data: Data) {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\nContent-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n".utf8))
    }

    func finalized() -> Data {
        var result = body
        result.append(Data("--\(boundary)--\r\n".utf8))
        return result
    }
}

// MARK: - OpenAI: speech to text + optional cleanup

enum OpenAI {
    static let host = "api.openai.com"
    private static let base = URL(string: "https://api.openai.com/v1/")!

    static func transcribe(wav: Data, apiKey: String, model: String, languages: [String],
                           prompt: String, keywords: [String]) async throws -> String {
        do {
            return try await transcribeOnce(wav: wav, apiKey: apiKey, model: model, languages: languages,
                                            prompt: prompt, keywords: keywords, extended: true)
        } catch let error as HTTPError where error.status == 400 {
            // Retry without the optional language/keyword fields in case this model rejects them.
            Log.error("Transcription request rejected (\(error.message)); retrying with basic parameters")
            return try await transcribeOnce(wav: wav, apiKey: apiKey, model: model, languages: languages,
                                            prompt: prompt, keywords: keywords, extended: false)
        }
    }

    private static func transcribeOnce(wav: Data, apiKey: String, model: String, languages: [String],
                                       prompt: String, keywords: [String], extended: Bool) async throws -> String {
        var form = MultipartForm()
        form.addField("model", model)
        form.addField("response_format", "json")
        if extended {
            if model.hasPrefix("gpt-transcribe") {
                for code in languages { form.addField("languages[]", code) }
                let forbidden = CharacterSet(charactersIn: "<>\r\n")
                for keyword in keywords.prefix(100) {
                    let clean = keyword.components(separatedBy: forbidden).joined().trimmed
                    if !clean.isEmpty { form.addField("keywords[]", clean) }
                }
            } else if languages.count == 1 {
                form.addField("language", languages[0])
            }
        }
        if !prompt.isEmpty { form.addField("prompt", String(prompt.prefix(600))) }
        form.addFile("file", filename: "dictation.wav", mimeType: "audio/wav", data: wav)

        var request = URLRequest(url: base.appendingPathComponent("audio/transcriptions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = form.finalized()

        let json = try await HTTP.json(request, provider: "OpenAI")
        guard let text = json["text"] as? String else { throw APIError("OpenAI returned no transcript") }
        return text
    }

    /// The fastest cleanup model, used for short pieces whichever model is chosen.
    static let fastModel = "gpt-6-luna"
    static let shortTextWords = 25

    static func modelForShortText(_ chosen: String) -> String {
        chosen.hasPrefix("gpt-6") ? fastModel : chosen // a model from another family was chosen on purpose: keep it
    }

    /// Text cleanup through the Responses API.
    static func complete(system: String, user: String, apiKey: String, model: String) async throws -> String {
        var body: [String: Any] = [
            "model": model,
            "instructions": system,
            "input": user,
            "max_output_tokens": 4096,
            "store": false,
        ]
        // Lowest-latency reasoning setting each model family accepts.
        let lowestEffort = (model.contains("astra") || model.contains("-sol")) ? "low" : "none"
        body["reasoning"] = ["effort": lowestEffort]
        do {
            return try await responses(body: body, apiKey: apiKey)
        } catch let error as HTTPError where error.status == 400 {
            Log.error("OpenAI rejected the cleanup request (\(error.message)); retrying without the reasoning setting")
            body.removeValue(forKey: "reasoning")
            return try await responses(body: body, apiKey: apiKey)
        }
    }

    private static func responses(body: [String: Any], apiKey: String) async throws -> String {
        var request = URLRequest(url: base.appendingPathComponent("responses"))
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let json = try await HTTP.json(request, provider: "OpenAI")
        if let text = json["output_text"] as? String, !text.isEmpty { return text }
        var texts: [String] = []
        for item in json["output"] as? [[String: Any]] ?? [] where item["type"] as? String == "message" {
            for part in item["content"] as? [[String: Any]] ?? [] {
                switch part["type"] as? String {
                case "output_text": if let text = part["text"] as? String { texts.append(text) }
                case "refusal": throw APIError("OpenAI declined to process the text")
                default: break
                }
            }
        }
        if texts.isEmpty, json["status"] as? String == "incomplete" { throw APIError("OpenAI response was incomplete") }
        return texts.joined()
    }
}

// MARK: - Anthropic: cleanup with Claude (Messages API over raw HTTPS; Swift has no official SDK)

enum Anthropic {
    static let host = "api.anthropic.com"
    private static let url = URL(string: "https://api.anthropic.com/v1/messages")!
    private static let apiVersion = "2026-10-21"

    static func complete(system: String, user: String, apiKey: String, model: String, fast: Bool) async throws -> String {
        var body: [String: Any] = [
            "model": model,
            "max_tokens": 8000,
            // The instructions are identical on every dictation: cache them so each request starts faster.
            "system": [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]]],
            "messages": [["role": "user", "content": user]],
            "output_config": ["effort": "low"], // short rewrite: keep thinking light for speed
        ]
        if fast && model.hasPrefix("claude-opus-5-5") { body["speed"] = "fast" }
        let fallback = supportsServerFallback(model)
        if fallback { body["fallbacks"] = "default" } // if the model declines, the API reroutes instead of failing
        do {
            return try await send(body: body, apiKey: apiKey, fallback: fallback)
        } catch let error as HTTPError where error.status == 429 && body["speed"] != nil {
            // Fast mode has its own rate limit: fall back to standard speed rather than failing.
            Log.error("Claude fast mode is rate limited; retrying at standard speed")
            body.removeValue(forKey: "speed")
            return try await send(body: body, apiKey: apiKey, fallback: fallback)
        } catch let error as HTTPError where error.status == 400 {
            // Older models may not accept effort, fast mode or fallbacks: retry with the minimal request.
            Log.error("Anthropic rejected the request (\(error.message)); retrying with a minimal request")
            body.removeValue(forKey: "output_config")
            body.removeValue(forKey: "fallbacks")
            body.removeValue(forKey: "speed")
            return try await send(body: body, apiKey: apiKey, fallback: false)
        }
    }

    static func supportsServerFallback(_ model: String) -> Bool {
        model.hasPrefix("claude-opus-5-5") || model.hasPrefix("claude-sonnet-5-5") || model.hasPrefix("claude-fable-5")
    }

    private static func send(body: [String: Any], apiKey: String, fallback: Bool) async throws -> String {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(apiVersion, forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        if fallback { request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let json = try await HTTP.json(request, provider: "Anthropic")
        let stopReason = json["stop_reason"] as? String
        if stopReason == "refusal" { throw APIError("Claude declined to process the text") }
        if stopReason == "max_tokens" { throw APIError("Claude's response was cut off") }
        let blocks = json["content"] as? [[String: Any]] ?? []
        // Content can include (empty) thinking blocks; only text blocks are the answer.
        return blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
    }

    static func modelURL(_ model: String) -> URL? {
        URL(string: "https://api.anthropic.com/v1/models/\(model)")
    }

    static var versionHeader: String { apiVersion }
}

// MARK: - Groq: free-tier cleanup through its OpenAI-compatible Chat Completions API

enum Groq {
    static let host = "api.groq.com"
    private static let url = URL(string: "https://api.groq.com/openai/v1/chat/completions")!

    static func complete(system: String, user: String, apiKey: String, model: String) async throws -> String {
        guard !apiKey.isEmpty else { throw APIError("No Groq API key saved") }
        var body: [String: Any] = [
            "model": model,
            "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
            "max_completion_tokens": 4096,
        ]
        if model.contains("gpt-oss") { body["reasoning_effort"] = "low" }
        do {
            return try await send(body: body, apiKey: apiKey)
        } catch let error as HTTPError where error.status == 400 && body["reasoning_effort"] != nil {
            body.removeValue(forKey: "reasoning_effort")
            return try await send(body: body, apiKey: apiKey)
        }
    }

    private static func send(body: [String: Any], apiKey: String) async throws -> String {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let json = try await HTTP.json(request, provider: "Groq")
        guard let choice = (json["choices"] as? [[String: Any]])?.first,
              let message = choice["message"] as? [String: Any],
              let content = message["content"] as? String else { throw APIError("Groq returned no text") }
        return content
    }
}

// MARK: - "Test" buttons in Settings (free calls: they only look up model metadata)

enum Verify {
    static func openAI(key: String, models: [String]) async -> String {
        guard !key.isEmpty else { return "No OpenAI key saved." }
        var missing: [String] = []
        for model in models where !model.isEmpty {
            guard let url = URL(string: "https://api.openai.com/v1/models/\(model)") else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            do {
                let (status, message) = try await HTTP.status(request, provider: "OpenAI")
                switch status {
                case 200: continue
                case 401: return "✗ OpenAI rejected the key (401)."
                case 404: missing.append(model)
                default: return "✗ \(message)"
                }
            } catch {
                return "✗ \(error.localizedDescription)"
            }
        }
        return missing.isEmpty
            ? "✓ Key works. Available: \(models.joined(separator: ", "))"
            : "⚠︎ Key works, but your account can't use: \(missing.joined(separator: ", "))"
    }

    static func groq(key: String, model: String) async -> String {
        guard !key.isEmpty else { return "No Groq key saved." }
        guard let url = URL(string: "https://api.groq.com/openai/v1/models/\(model)") else { return "✗ Invalid model name." }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        do {
            let (status, message) = try await HTTP.status(request, provider: "Groq")
            switch status {
            case 200: return "✓ Key works. \(model) is available."
            case 401: return "✗ Groq rejected the key (401)."
            case 404: return "⚠︎ Key works, but \(model) wasn't found."
            default: return "✗ \(message)"
            }
        } catch {
            return "✗ \(error.localizedDescription)"
        }
    }

    static func anthropic(key: String, model: String) async -> String {
        guard !key.isEmpty else { return "No Anthropic key saved." }
        guard let url = Anthropic.modelURL(model) else { return "✗ Invalid model name." }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue(Anthropic.versionHeader, forHTTPHeaderField: "anthropic-version")
        do {
            let (status, message) = try await HTTP.status(request, provider: "Anthropic")
            switch status {
            case 200: return "✓ Key works. \(model) is available."
            case 401: return "✗ Anthropic rejected the key (401)."
            case 404: return "⚠︎ Key works, but \(model) wasn't found."
            default: return "✗ \(message)"
            }
        } catch {
            return "✗ \(error.localizedDescription)"
        }
    }
}
