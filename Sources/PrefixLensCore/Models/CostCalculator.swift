import Foundation

/// Per-million-token pricing profile for a specific model.
public struct ModelPricing: Codable, Sendable, Equatable, Hashable {
    public let canonicalModelName: String
    public let inputPerMillion: Double
    public let cacheWritePerMillion: Double
    public let cacheWrite1hPerMillion: Double
    public let cacheReadPerMillion: Double
    public let outputPerMillion: Double

    public init(
        canonicalModelName: String,
        inputPerMillion: Double,
        cacheWritePerMillion: Double,
        cacheWrite1hPerMillion: Double? = nil,
        cacheReadPerMillion: Double,
        outputPerMillion: Double
    ) {
        self.canonicalModelName = canonicalModelName
        self.inputPerMillion = inputPerMillion
        self.cacheWritePerMillion = cacheWritePerMillion
        self.cacheWrite1hPerMillion = cacheWrite1hPerMillion ?? cacheWritePerMillion
        self.cacheReadPerMillion = cacheReadPerMillion
        self.outputPerMillion = outputPerMillion
    }
}

/// Complete USD financial breakdown for a single LLM inference call.
public struct CostBreakdown: Codable, Sendable, Equatable, Hashable {
    public let pricing: ModelPricing
    /// Actual USD spent including uncached input, cache write, cache read, and output.
    public let actualUSD: Double
    /// USD saved on prompt tokens served from cache (`cacheRead * (inputRate - cacheReadRate)`).
    public let savedUSD: Double
    /// Excess USD burned because an expected cacheable prefix missed (`0` when `rootCause == .cacheHit`).
    public let wastedUSD: Double
    /// What this call would have cost with zero caching enabled.
    public let uncachedBaselineUSD: Double

    public init(
        pricing: ModelPricing,
        actualUSD: Double,
        savedUSD: Double,
        wastedUSD: Double,
        uncachedBaselineUSD: Double
    ) {
        self.pricing = pricing
        self.actualUSD = actualUSD
        self.savedUSD = savedUSD
        self.wastedUSD = wastedUSD
        self.uncachedBaselineUSD = uncachedBaselineUSD
    }
}

/// Built-in 2026 LLM pricing ledger covering Anthropic, OpenAI, Gemini, and DeepSeek models.
public enum CostCalculator {
    private static let oneMillion: Double = 1_000_000.0

    public static let catalog: [(patterns: [String], pricing: ModelPricing)] = [
        // Anthropic Claude 4 / 3.7 / 3.5 series (5m write = 1.25x, 1h write = 2.0x, read = 0.10x)
        (
            ["claude-opus-4", "claude-4-opus"],
            ModelPricing(
                canonicalModelName: "claude-opus-4",
                inputPerMillion: 15.00,
                cacheWritePerMillion: 18.75,
                cacheWrite1hPerMillion: 30.00,
                cacheReadPerMillion: 1.50,
                outputPerMillion: 75.00
            )
        ),
        (
            ["claude-sonnet-4", "claude-4-sonnet", "claude-3-7-sonnet", "claude-3.7-sonnet"],
            ModelPricing(
                canonicalModelName: "claude-sonnet-4",
                inputPerMillion: 3.00,
                cacheWritePerMillion: 3.75,
                cacheWrite1hPerMillion: 6.00,
                cacheReadPerMillion: 0.30,
                outputPerMillion: 15.00
            )
        ),
        (
            ["claude-haiku-4-5", "claude-haiku-4.5", "claude-4-5-haiku"],
            ModelPricing(
                canonicalModelName: "claude-haiku-4-5",
                inputPerMillion: 1.00,
                cacheWritePerMillion: 1.25,
                cacheWrite1hPerMillion: 2.00,
                cacheReadPerMillion: 0.10,
                outputPerMillion: 5.00
            )
        ),
        (
            ["claude-3-5-haiku", "claude-3.5-haiku", "claude-haiku"],
            ModelPricing(
                canonicalModelName: "claude-3-5-haiku",
                inputPerMillion: 0.80,
                cacheWritePerMillion: 1.00,
                cacheWrite1hPerMillion: 1.60,
                cacheReadPerMillion: 0.08,
                outputPerMillion: 4.00
            )
        ),

        // OpenAI GPT-5 / GPT-4.1 / o3 / o4-mini / GPT-4o
        (
            ["gpt-5-nano"],
            ModelPricing(
                canonicalModelName: "gpt-5-nano",
                inputPerMillion: 0.05,
                cacheWritePerMillion: 0.05,
                cacheReadPerMillion: 0.005,
                outputPerMillion: 0.40
            )
        ),
        (
            ["gpt-5-mini"],
            ModelPricing(
                canonicalModelName: "gpt-5-mini",
                inputPerMillion: 0.25,
                cacheWritePerMillion: 0.25,
                cacheReadPerMillion: 0.025,
                outputPerMillion: 2.00
            )
        ),
        (
            ["gpt-5"],
            ModelPricing(
                canonicalModelName: "gpt-5",
                inputPerMillion: 1.25,
                cacheWritePerMillion: 1.25,
                cacheReadPerMillion: 0.125,
                outputPerMillion: 10.00
            )
        ),
        (
            ["gpt-4.1-nano"],
            ModelPricing(
                canonicalModelName: "gpt-4.1-nano",
                inputPerMillion: 0.10,
                cacheWritePerMillion: 0.10,
                cacheReadPerMillion: 0.025,
                outputPerMillion: 0.40
            )
        ),
        (
            ["gpt-4.1-mini"],
            ModelPricing(
                canonicalModelName: "gpt-4.1-mini",
                inputPerMillion: 0.40,
                cacheWritePerMillion: 0.40,
                cacheReadPerMillion: 0.10,
                outputPerMillion: 1.60
            )
        ),
        (
            ["gpt-4.1"],
            ModelPricing(
                canonicalModelName: "gpt-4.1",
                inputPerMillion: 2.00,
                cacheWritePerMillion: 2.00,
                cacheReadPerMillion: 0.50,
                outputPerMillion: 8.00
            )
        ),
        (
            ["o4-mini"],
            ModelPricing(
                canonicalModelName: "o4-mini",
                inputPerMillion: 1.10,
                cacheWritePerMillion: 1.10,
                cacheReadPerMillion: 0.275,
                outputPerMillion: 4.40
            )
        ),
        (
            ["o3-mini"],
            ModelPricing(
                canonicalModelName: "o3-mini",
                inputPerMillion: 1.10,
                cacheWritePerMillion: 1.10,
                cacheReadPerMillion: 0.55,
                outputPerMillion: 4.40
            )
        ),
        (
            ["o3"],
            ModelPricing(
                canonicalModelName: "o3",
                inputPerMillion: 2.00,
                cacheWritePerMillion: 2.00,
                cacheReadPerMillion: 0.50,
                outputPerMillion: 8.00
            )
        ),
        (
            ["gpt-4o-mini"],
            ModelPricing(
                canonicalModelName: "gpt-4o-mini",
                inputPerMillion: 0.15,
                cacheWritePerMillion: 0.15,
                cacheReadPerMillion: 0.075,
                outputPerMillion: 0.60
            )
        ),
        (
            ["gpt-4o"],
            ModelPricing(
                canonicalModelName: "gpt-4o",
                inputPerMillion: 2.50,
                cacheWritePerMillion: 2.50,
                cacheReadPerMillion: 1.25,
                outputPerMillion: 10.00
            )
        ),

        // Google Gemini 2.5 series
        (
            ["gemini-2.5-flash-lite", "gemini-2.0-flash-lite"],
            ModelPricing(
                canonicalModelName: "gemini-2.5-flash-lite",
                inputPerMillion: 0.10,
                cacheWritePerMillion: 0.10,
                cacheReadPerMillion: 0.025,
                outputPerMillion: 0.40
            )
        ),
        (
            ["gemini-2.5-flash", "gemini-2.0-flash"],
            ModelPricing(
                canonicalModelName: "gemini-2.5-flash",
                inputPerMillion: 0.30,
                cacheWritePerMillion: 0.30,
                cacheReadPerMillion: 0.075,
                outputPerMillion: 2.50
            )
        ),
        (
            ["gemini-2.5-pro"],
            ModelPricing(
                canonicalModelName: "gemini-2.5-pro",
                inputPerMillion: 1.25,
                cacheWritePerMillion: 1.25,
                cacheReadPerMillion: 0.3125,
                outputPerMillion: 10.00
            )
        ),

        // DeepSeek V3 / R1
        (
            ["deepseek-reasoner", "deepseek-r1"],
            ModelPricing(
                canonicalModelName: "deepseek-r1",
                inputPerMillion: 0.55,
                cacheWritePerMillion: 0.55,
                cacheReadPerMillion: 0.14,
                outputPerMillion: 2.19
            )
        ),
        (
            ["deepseek-chat", "deepseek-v3"],
            ModelPricing(
                canonicalModelName: "deepseek-v3",
                inputPerMillion: 0.27,
                cacheWritePerMillion: 0.27,
                cacheReadPerMillion: 0.07,
                outputPerMillion: 1.10
            )
        )
    ]

    public static func pricing(for model: String, provider: ProviderKind = .custom) -> ModelPricing {
        let normalized = normalizeModelName(model)
        for entry in catalog {
            if entry.patterns.contains(where: { normalized.contains($0) }) {
                return entry.pricing
            }
        }
        // Fallback default pricing based on provider family when an unknown model snapshot appears.
        switch provider {
        case .anthropic:
            return catalog[1].pricing // claude-sonnet-4
        case .openai:
            return catalog[9].pricing // gpt-4.1
        case .gemini:
            return catalog[17].pricing // gemini-2.5-pro
        case .openrouter, .custom:
            return ModelPricing(
                canonicalModelName: model.isEmpty ? "unknown" : model,
                inputPerMillion: 2.00,
                cacheWritePerMillion: 2.00,
                cacheReadPerMillion: 0.50,
                outputPerMillion: 8.00
            )
        }
    }

    public static func normalizeModelName(_ model: String) -> String {
        let lower = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let slashIndex = lower.lastIndex(of: "/") {
            return String(lower[lower.index(after: slashIndex)...])
        }
        return lower
    }

    /// Computes actual, saved, and wasted USD for a single request.
    /// - Parameters:
    ///   - usage: Normalized token usage.
    ///   - model: Model identifier string.
    ///   - rootCause: Classified cache diagnosis.
    ///   - expectedCacheableTokens: Tokens from prior prefix (or static prompt) that should have hit cache.
    ///   - usesOneHourCacheTTL: True when Anthropic 1h ephemeral cache write rate applies.
    public static func calculate(
        usage: TokenUsage,
        model: String,
        rootCause: RootCause,
        expectedCacheableTokens: Int? = nil,
        usesOneHourCacheTTL: Bool = false
    ) -> CostBreakdown {
        let price = pricing(for: model, provider: usage.provider)
        let writeRate = usesOneHourCacheTTL ? price.cacheWrite1hPerMillion : price.cacheWritePerMillion

        let uncachedIn = Double(usage.uncachedInputTokens)
        let cacheWrite = Double(usage.cacheCreationTokens)
        let cacheRead = Double(usage.cacheReadTokens)
        let output = Double(usage.outputTokens)
        let totalPrompt = Double(usage.totalPromptTokens)

        let actualPromptCost = (
            uncachedIn * price.inputPerMillion +
            cacheWrite * writeRate +
            cacheRead * price.cacheReadPerMillion
        ) / oneMillion
        let outputCost = (output * price.outputPerMillion) / oneMillion
        let actualUSD = actualPromptCost + outputCost

        let uncachedBaselineUSD = (totalPrompt * price.inputPerMillion) / oneMillion + outputCost

        let savedUSD = max(0.0, (cacheRead * (price.inputPerMillion - price.cacheReadPerMillion)) / oneMillion)

        let wastedUSD: Double
        if rootCause == .cacheHit {
            wastedUSD = 0.0
        } else {
            let uncachedPool = max(0, usage.uncachedInputTokens + usage.cacheCreationTokens)
            let missedTokens: Int
            if let expected = expectedCacheableTokens {
                missedTokens = min(uncachedPool, max(0, expected))
            } else {
                // Conservative estimate when no prior turn baseline was supplied.
                missedTokens = uncachedPool
            }

            // Reallocate `missedTokens` out of cacheWrite first (to capture 1.25x surcharge), then uncachedInput.
            let missedFromWrite = min(usage.cacheCreationTokens, missedTokens)
            let missedFromUncached = max(0, min(usage.uncachedInputTokens, missedTokens - missedFromWrite))

            let writeExcess = Double(missedFromWrite) * max(0.0, writeRate - price.cacheReadPerMillion)
            let inputExcess = Double(missedFromUncached) * max(0.0, price.inputPerMillion - price.cacheReadPerMillion)
            wastedUSD = max(0.0, (writeExcess + inputExcess) / oneMillion)
        }

        return CostBreakdown(
            pricing: price,
            actualUSD: actualUSD,
            savedUSD: savedUSD,
            wastedUSD: wastedUSD,
            uncachedBaselineUSD: uncachedBaselineUSD
        )
    }
}
