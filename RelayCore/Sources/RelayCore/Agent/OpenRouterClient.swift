import Foundation

/// Calls OpenRouter's chat completions endpoint. Every request asks OpenRouter to route
/// only to providers with zero data retention that don't collect prompts, so message
/// text is processed but not stored. Nothing here logs request or response content.
public final class OpenRouterClient: ModelClient {
    public static let defaultModel = "deepseek/deepseek-v4.1-flash-1214"
    public static let alternativeModel = "thinkingmachines/inkling-2-small"
    public static let endpoint = URL(string: "https://openrouter.ai/api/v1/chat/completions")!

    public let apiKey: String
    public let modelName: String
    public var temperature: Double
    public var maxTokens: Int
    public var timeout: TimeInterval
    /// Ask the provider not to spend time on hidden reasoning; replies here are short.
    public var disableReasoning: Bool
    /// How OpenRouter picks among the zero-retention providers: "latency" (default),
    /// "throughput" or "price".
    public var providerSort: String?
    /// Effort to ask for when a model can't turn reasoning off ("minimal", "low", ...).
    public var reasoningEffort: String
    private let session: URLSession

    public init(apiKey: String, model: String = OpenRouterClient.defaultModel, temperature: Double = 0.7,
                maxTokens: Int = 300, timeout: TimeInterval = 20, disableReasoning: Bool = true,
                providerSort: String? = "latency", reasoningEffort: String = "minimal",
                session: URLSession = .shared) {
        self.apiKey = apiKey
        self.modelName = model
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.timeout = timeout
        self.disableReasoning = disableReasoning
        self.providerSort = providerSort
        self.reasoningEffort = reasoningEffort
        self.session = session
    }

    /// The request body, exposed for tests.
    public func body(messages: [ChatMessage], tools: [[String: Any]]) -> [String: Any] {
        var body: [String: Any] = [
            "model": modelName,
            "messages": messages.map(\.json),
            "temperature": temperature,
            "max_tokens": maxTokens,
        ]
        var provider: [String: Any] = ["zdr": true, "data_collection": "deny"]
        if let providerSort { provider["sort"] = providerSort }
        body["provider"] = provider
        if !tools.isEmpty {
            body["tools"] = tools
            body["tool_choice"] = "auto"
        }
        body["reasoning"] = disableReasoning ? ["enabled": false] : ["effort": reasoningEffort, "exclude": true]
        return body
    }

    public func complete(messages: [ChatMessage], tools: [[String: Any]]) async throws -> ModelResponse {
        do {
            return try await send(messages: messages, tools: tools)
        } catch ModelError.http(let status, let message) where status == 400 && disableReasoning
                    && message.lowercased().contains("reasoning") {
            // Some models (e.g. Inkling 2 Small) can't turn reasoning off: use the least.
            disableReasoning = false
            return try await send(messages: messages, tools: tools)
        }
    }

    private func send(messages: [ChatMessage], tools: [[String: Any]]) async throws -> ModelResponse {
        guard !apiKey.trimmingCharacters(in: .whitespaces).isEmpty else { throw ModelError.missingKey }
        var request = URLRequest(url: Self.endpoint, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Relay", forHTTPHeaderField: "X-Title")
        request.httpBody = try JSONSerialization.data(withJSONObject: body(messages: messages, tools: tools))

        let start = Date()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw ModelError.timeout
        } catch {
            throw ModelError.transport(error.localizedDescription)
        }
        let latency = Date().timeIntervalSince(start) * 1000
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(status) else {
            let message = ((json?["error"] as? [String: Any])?["message"] as? String) ?? HTTPURLResponse.localizedString(forStatusCode: status)
            throw ModelError.http(status: status, message: message)
        }
        guard let json else { throw ModelError.badResponse("not JSON") }
        return try Self.parse(json, latencyMs: latency)
    }

    /// Parses an OpenAI-style completion. Exposed for tests.
    public static func parse(_ json: [String: Any], latencyMs: Double) throws -> ModelResponse {
        if let error = json["error"] as? [String: Any] {
            throw ModelError.http(status: (error["code"] as? Int) ?? 0, message: (error["message"] as? String) ?? "error")
        }
        guard let choice = (json["choices"] as? [[String: Any]])?.first,
              let message = choice["message"] as? [String: Any] else {
            throw ModelError.badResponse("no choices")
        }
        let text = (message["content"] as? String)?.nonEmpty
        var calls: [ToolCall] = []
        for (i, raw) in ((message["tool_calls"] as? [[String: Any]]) ?? []).enumerated() {
            guard let fn = raw["function"] as? [String: Any], let name = fn["name"] as? String else { continue }
            let args: String
            if let s = fn["arguments"] as? String {
                args = s
            } else if let obj = fn["arguments"], JSONSerialization.isValidJSONObject(obj),
                      let data = try? JSONSerialization.data(withJSONObject: obj) {
                args = String(decoding: data, as: UTF8.self)
            } else {
                args = "{}"
            }
            calls.append(ToolCall(id: (raw["id"] as? String) ?? "call_\(i)", name: name, arguments: args))
        }
        let usage = json["usage"] as? [String: Any]
        return ModelResponse(text: text, toolCalls: calls,
                             usage: TokenUsage(prompt: (usage?["prompt_tokens"] as? Int) ?? 0,
                                               completion: (usage?["completion_tokens"] as? Int) ?? 0),
                             latencyMs: latencyMs, provider: json["provider"] as? String)
    }
}
