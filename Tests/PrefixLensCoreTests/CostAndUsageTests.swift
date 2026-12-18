import Foundation
import Testing
@testable import PrefixLensCore

@Suite("Cost & Token Usage")
struct CostAndUsageTests {

    @Test("Anthropic non-inclusive input_tokens calculation")
    func anthropicTokenMath() {
        let usage = TokenUsage(
            provider: .anthropic,
            rawInputTokens: 200,
            cacheCreationTokens: 800,
            cacheReadTokens: 9000,
            outputTokens: 300
        )
        #expect(usage.uncachedInputTokens == 200)
        #expect(usage.totalPromptTokens == 10_000)
        #expect(abs(usage.cacheHitRate - 0.90) < 0.0001)
    }

    @Test("OpenAI & Gemini inclusive prompt_tokens calculation")
    func openAIAndGeminiTokenMath() {
        let openAI = TokenUsage(provider: .openai, rawInputTokens: 10_000, cacheReadTokens: 7_500, outputTokens: 250)
        #expect(openAI.uncachedInputTokens == 2_500)
        #expect(openAI.totalPromptTokens == 10_000)
        #expect(abs(openAI.cacheHitRate - 0.75) < 0.0001)

        let gemini = TokenUsage(provider: .gemini, rawInputTokens: 8_000, cacheReadTokens: 6_000, outputTokens: 100)
        #expect(gemini.uncachedInputTokens == 2_000)
        #expect(gemini.totalPromptTokens == 8_000)
        #expect(abs(gemini.cacheHitRate - 0.75) < 0.0001)
    }

    @Test("2026 model catalog matches snapshot and OpenRouter prefixes")
    func modelCatalogResolution() {
        #expect(CostCalculator.pricing(for: "claude-sonnet-4-20250514", provider: .anthropic).canonicalModelName == "claude-sonnet-4")
        #expect(CostCalculator.pricing(for: "anthropic/claude-opus-4-20250514", provider: .openrouter).inputPerMillion == 15.0)
        #expect(CostCalculator.pricing(for: "gpt-4.1-mini", provider: .openai).cacheReadPerMillion == 0.10)
        #expect(CostCalculator.pricing(for: "gpt-5", provider: .openai).cacheReadPerMillion == 0.125)
        #expect(CostCalculator.pricing(for: "gemini-2.5-pro", provider: .gemini).cacheReadPerMillion == 0.3125)
        #expect(CostCalculator.pricing(for: "deepseek/deepseek-r1", provider: .openrouter).canonicalModelName == "deepseek-r1")
    }

    @Test("Wasted USD accounts for Anthropic 1.25x cache write surcharge vs cacheHit zero waste")
    func wastedUSDAccuracy() {
        // Missed 10,000 tokens written at $3.75/1M instead of read at $0.30/1M -> excess = $3.45/1M * 0.01 = $0.0345
        let missUsage = TokenUsage(provider: .anthropic, rawInputTokens: 100, cacheCreationTokens: 10_000, cacheReadTokens: 0, outputTokens: 0)
        let missCost = CostCalculator.calculate(
            usage: missUsage,
            model: "claude-sonnet-4",
            rootCause: .dynamicTimestampInSystem,
            expectedCacheableTokens: 10_000
        )
        #expect(abs(missCost.actualUSD - 0.0378) < 1e-6)
        #expect(abs(missCost.wastedUSD - 0.0345) < 1e-6)
        #expect(missCost.savedUSD == 0.0)

        let hitUsage = TokenUsage(provider: .anthropic, rawInputTokens: 100, cacheCreationTokens: 0, cacheReadTokens: 10_000, outputTokens: 0)
        let hitCost = CostCalculator.calculate(usage: hitUsage, model: "claude-sonnet-4", rootCause: .cacheHit)
        #expect(hitCost.wastedUSD == 0.0)
        #expect(abs(hitCost.savedUSD - 0.027) < 1e-6)
    }

    @Test("OpenAI GPT-4.1 75% discount saved and wasted math")
    func openAICostMath() {
        let usage = TokenUsage(provider: .openai, rawInputTokens: 10_000, cacheReadTokens: 0, outputTokens: 1_000)
        let cost = CostCalculator.calculate(
            usage: usage,
            model: "gpt-4.1",
            rootCause: .toolOrderDrift,
            expectedCacheableTokens: 8_000
        )
        // 8,000 * ($2.00 - $0.50) / 1M = $0.012
        #expect(abs(cost.wastedUSD - 0.012) < 1e-6)
        #expect(abs(cost.actualUSD - 0.028) < 1e-6)
    }
}
