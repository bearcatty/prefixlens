import Foundation

/// Canonical root-cause classification for prompt cache hits and misses.
public enum RootCause: String, Codable, Sendable, CaseIterable, Hashable {
    case dynamicTimestampInSystem
    case toolOrderDrift
    case midHistoryMutation
    case missingCacheBreakpoint
    case ttlExpired
    case modelOrSystemSwitch
    case cacheHit

    public var isHealthy: Bool {
        self == .cacheHit
    }

    public var title: String {
        switch self {
        case .dynamicTimestampInSystem: return "Dynamic Timestamp / Nonce in System Prompt"
        case .toolOrderDrift: return "Tool Array Order / Definition Drift"
        case .midHistoryMutation: return "Mid-History Message Mutation"
        case .missingCacheBreakpoint: return "Missing Cache Breakpoint (>1024 Tokens)"
        case .ttlExpired: return "Prompt Cache TTL Expired (>5m)"
        case .modelOrSystemSwitch: return "Model or Full System Prompt Switch"
        case .cacheHit: return "Prefix Cache Hit"
        }
    }

    public var shortLabel: String {
        rawValue
    }

    /// Actionable remediation guidance including concrete code adjustments.
    public func remediationSuggestion(for provider: ProviderKind, path: String?) -> String {
        let targetPath = path ?? "prompt"
        switch self {
        case .dynamicTimestampInSystem:
            return """
            Move volatile timestamps, UUIDs, or session nonces out of `\(targetPath)` into the trailing user turn:
            // Before: system = "You are an agent. Now: \\(ISO8601DateFormatter().string(from: .now))"
            // After:  keep system static; append "[Context: time=\\(now)]" to the newest user message.
            """
        case .toolOrderDrift:
            return """
            Deterministically sort `tools` by name before serializing the request body (`\(targetPath)`):
            // Swift/TS/Python: tools.sort { $0.name < $1.name }  # or tools = sorted(tools, key=lambda t: t["name"])
            """
        case .midHistoryMutation:
            return """
            Keep `messages` strictly append-only prior to cache breakpoints (`\(targetPath)` mutated earlier history).
            Avoid mutating or sliding-window truncating early turns in-place; flush summarization only at segment boundaries.
            """
        case .missingCacheBreakpoint:
            switch provider {
            case .anthropic, .openrouter:
                return """
                Prompt exceeds 1024 tokens without an explicit `cache_control` breakpoint. Add on the last static block:
                "cache_control": { "type": "ephemeral" }
                """
            case .gemini:
                return """
                Large prompt (>1024 tokens) saw 0 cached tokens. Pin the static prefix with Gemini `cachedContents` or keep prefix byte-identical.
                """
            case .openai, .custom:
                return """
                Prompt exceeds 1024 tokens with 0 cached tokens. Ensure `prompt_cache_key` is stable and static instructions lead the prompt.
                """
            }
        case .ttlExpired:
            return """
            Gap between identical-prefix turns exceeded the 5-minute ephemeral cache TTL.
            For Anthropic, upgrade long-lived breakpoints to `"cache_control": { "type": "ephemeral", "ttl": "1h" }` or batch turns within 5m.
            """
        case .modelOrSystemSwitch:
            return """
            Model or complete system prompt changed at `\(targetPath)`, resetting the prefix cache namespace.
            Keep secondary sub-tasks (summarization/routing) on a separate `sessionKey` or dedicated worker pool.
            """
        case .cacheHit:
            return "Prefix cache is healthy; keep static tools, system prompt, and prior turns byte-identical."
        }
    }
}
