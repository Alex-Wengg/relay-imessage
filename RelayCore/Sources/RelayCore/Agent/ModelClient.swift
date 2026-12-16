import Foundation

/// One tool call the model asked for. `arguments` is the raw JSON string from the model.
public struct ToolCall: Equatable, Sendable {
    public var id: String
    public var name: String
    public var arguments: String
    public init(id: String, name: String, arguments: String) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }
}

/// A chat message in the OpenAI-compatible format OpenRouter accepts.
public struct ChatMessage: Equatable, Sendable {
    public enum Role: String, Sendable { case system, user, assistant, tool }
    public var role: Role
    public var content: String?
    public var toolCalls: [ToolCall] = []
    public var toolCallID: String?

    public static func system(_ text: String) -> ChatMessage { ChatMessage(role: .system, content: text) }
    public static func user(_ text: String) -> ChatMessage { ChatMessage(role: .user, content: text) }
    public static func assistant(_ text: String?, toolCalls: [ToolCall] = []) -> ChatMessage {
        ChatMessage(role: .assistant, content: text, toolCalls: toolCalls)
    }
    public static func tool(id: String, content: String) -> ChatMessage {
        ChatMessage(role: .tool, content: content, toolCallID: id)
    }

    /// The JSON object sent on the wire.
    public var json: [String: Any] {
        var out: [String: Any] = ["role": role.rawValue]
        out["content"] = content ?? NSNull()
        if !toolCalls.isEmpty {
            out["tool_calls"] = toolCalls.map {
                ["id": $0.id, "type": "function", "function": ["name": $0.name, "arguments": $0.arguments]]
            }
        }
        if let toolCallID { out["tool_call_id"] = toolCallID }
        return out
    }
}

public struct TokenUsage: Equatable, Sendable {
    public var prompt = 0
    public var completion = 0
    public init(prompt: Int = 0, completion: Int = 0) {
        self.prompt = prompt
        self.completion = completion
    }
    public static func + (a: TokenUsage, b: TokenUsage) -> TokenUsage {
        TokenUsage(prompt: a.prompt + b.prompt, completion: a.completion + b.completion)
    }
}

public struct ModelResponse: Sendable {
    public var text: String?
    public var toolCalls: [ToolCall]
    public var usage: TokenUsage
    /// Wall-clock time of the request, in milliseconds.
    public var latencyMs: Double
    /// Which provider served the request, as OpenRouter reports it.
    public var provider: String?
    public init(text: String?, toolCalls: [ToolCall] = [], usage: TokenUsage = TokenUsage(), latencyMs: Double = 0,
                provider: String? = nil) {
        self.text = text
        self.toolCalls = toolCalls
        self.usage = usage
        self.latencyMs = latencyMs
        self.provider = provider
    }
}

public enum ModelError: Error, LocalizedError, Equatable {
    case missingKey
    case http(status: Int, message: String)
    case timeout
    case transport(String)
    case badResponse(String)

    public var errorDescription: String? {
        switch self {
        case .missingKey: return "No OpenRouter API key is set."
        case .http(let status, let message): return "The model service returned HTTP \(status): \(message)"
        case .timeout: return "The model didn't answer in time."
        case .transport(let m): return "Network error: \(m)"
        case .badResponse(let m): return "Unexpected response from the model service: \(m)"
        }
    }
}

/// Anything that can answer a chat request with optional tools. `tools` uses the
/// OpenAI function-tool schema; an empty list means no tools.
public protocol ModelClient {
    var modelName: String { get }
    func complete(messages: [ChatMessage], tools: [[String: Any]]) async throws -> ModelResponse
}
