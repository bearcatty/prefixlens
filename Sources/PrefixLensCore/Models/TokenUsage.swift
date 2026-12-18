import Foundation

/// Normalized token usage extracted from streaming SSE events or non-streaming JSON responses.
public struct TokenUsage: Codable, Sendable, Equatable, Hashable {
    public let provider: ProviderKind
    /// Provider-reported input/prompt count (for Anthropic: uncached only; for OpenAI/Gemini: total prompt).
    public let rawInputTokens: Int
    /// Tokens written into cache (Anthropic `cache_creation_input_tokens`).
    public let cacheCreationTokens: Int
    /// Tokens served from cache (`cache_read_input_tokens`, `cached_tokens`, `cachedContentTokenCount`).
    public let cacheReadTokens: Int
    /// Generated output/completion tokens.
    public let outputTokens: Int

    public init(
        provider: ProviderKind,
        rawInputTokens: Int = 0,
        cacheCreationTokens: Int = 0,
        cacheReadTokens: Int = 0,
        outputTokens: Int = 0
    ) {
        self.provider = provider
        self.rawInputTokens = max(0, rawInputTokens)
        self.cacheCreationTokens = max(0, cacheCreationTokens)
        self.cacheReadTokens = max(0, cacheReadTokens)
        self.outputTokens = max(0, outputTokens)
    }

    /// Uncached input tokens billed at 1.0x base input rate.
    public var uncachedInputTokens: Int {
        switch provider {
        case .anthropic:
            return rawInputTokens
        case .openai, .gemini, .openrouter, .custom:
            // OpenAI `prompt_tokens` and Gemini `promptTokenCount` are inclusive of cached tokens.
            return max(0, rawInputTokens - cacheReadTokens - cacheCreationTokens)
        }
    }

    /// Total prompt tokens evaluated by the model.
    public var totalPromptTokens: Int {
        switch provider {
        case .anthropic:
            return rawInputTokens + cacheCreationTokens + cacheReadTokens
        case .openai, .gemini, .openrouter, .custom:
            return max(rawInputTokens, cacheReadTokens + cacheCreationTokens)
        }
    }

    /// Ratio of prompt tokens served from cache in `[0.0, 1.0]`.
    public var cacheHitRate: Double {
        let total = totalPromptTokens
        guard total > 0 else { return 0.0 }
        return min(1.0, max(0.0, Double(cacheReadTokens) / Double(total)))
    }

    public static let zero = TokenUsage(provider: .custom)
}
