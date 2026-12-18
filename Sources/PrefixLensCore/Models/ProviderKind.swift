import Foundation

/// Supported upstream LLM API providers.
public enum ProviderKind: String, Codable, Sendable, CaseIterable, Hashable {
    case anthropic
    case openai
    case gemini
    case openrouter
    case custom

    public var displayName: String {
        switch self {
        case .anthropic: return "Anthropic"
        case .openai: return "OpenAI"
        case .gemini: return "Gemini"
        case .openrouter: return "OpenRouter"
        case .custom: return "Custom"
        }
    }

    /// Default cache TTL in seconds for prompt prefixes when no explicit extended TTL is set.
    public var defaultCacheTTLSeconds: TimeInterval {
        switch self {
        case .anthropic: return 300      // 5-minute ephemeral default
        case .openai: return 300         // 5-10 min automatic prompt cache window
        case .gemini: return 300         // implicit/context default baseline
        case .openrouter: return 300
        case .custom: return 300
        }
    }

    /// Minimum prompt token count typically required before providers activate prefix caching.
    public var minimumCacheableTokens: Int {
        switch self {
        case .anthropic: return 1024
        case .openai: return 1024
        case .gemini: return 1024
        case .openrouter: return 1024
        case .custom: return 1024
        }
    }
}
