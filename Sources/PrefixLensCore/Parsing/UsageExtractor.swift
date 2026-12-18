import Foundation

/// Extracted token usage plus optional response-reported model name.
public struct ExtractedUsage: Sendable, Equatable {
    public let usage: TokenUsage
    public let model: String?

    public init(usage: TokenUsage, model: String? = nil) {
        self.usage = usage
        self.model = model
    }
}

/// Extracts normalized `TokenUsage` and model metadata from both SSE streams and non-streaming JSON responses
/// across Anthropic, OpenAI (Chat Completions + Responses API), OpenRouter, and Gemini.
public enum UsageExtractor {

    /// Stateful accumulator for incremental SSE parsing during zero-buffering proxy streaming.
    public struct StreamAccumulator: Sendable {
        public let provider: ProviderKind
        private var sseParser = SSEParser()
        private var rawBuffer = Data()
        private var observedModel: String?
        private var rawInputTokens: Int = 0
        private var cacheCreationTokens: Int = 0
        private var cacheReadTokens: Int = 0
        private var outputTokens: Int = 0
        private var sawStructuredEvent = false

        public init(provider: ProviderKind) {
            self.provider = provider
        }

        public mutating func feed(_ chunk: Data, isSSE: Bool) {
            if isSSE {
                let events = sseParser.feed(chunk)
                for event in events {
                    consumeSSEEvent(event)
                }
            } else {
                rawBuffer.append(chunk)
            }
        }

        public mutating func finalize(isSSE: Bool) -> ExtractedUsage {
            if isSSE {
                let trailing = sseParser.finish()
                for event in trailing {
                    consumeSSEEvent(event)
                }
            } else if !sawStructuredEvent && !rawBuffer.isEmpty {
                consumeNonStreamingBody(rawBuffer)
            }
            return ExtractedUsage(
                usage: TokenUsage(
                    provider: provider,
                    rawInputTokens: rawInputTokens,
                    cacheCreationTokens: cacheCreationTokens,
                    cacheReadTokens: cacheReadTokens,
                    outputTokens: outputTokens
                ),
                model: observedModel
            )
        }

        private mutating func consumeSSEEvent(_ event: SSEEvent) {
            let trimmed = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "[DONE]",
                  let data = trimmed.data(using: .utf8),
                  let json = try? JSONValue.parse(from: data)
            else {
                return
            }
            sawStructuredEvent = true
            merge(json: json)
        }

        private mutating func consumeNonStreamingBody(_ body: Data) {
            guard let json = try? JSONValue.parse(from: body) else { return }
            switch json {
            case .array(let elements):
                // Gemini `:streamGenerateContent` without `alt=sse` returns a JSON array of response chunks.
                for item in elements {
                    merge(json: item)
                }
            default:
                merge(json: json)
            }
        }

        private mutating func merge(json: JSONValue) {
            if let model = json["model"]?.stringValue, !model.isEmpty {
                observedModel = model
            } else if let model = json["modelVersion"]?.stringValue, !model.isEmpty {
                observedModel = model
            } else if let model = json["message"]?["model"]?.stringValue, !model.isEmpty {
                observedModel = model
            } else if let model = json["response"]?["model"]?.stringValue, !model.isEmpty {
                observedModel = model
            }

            switch provider {
            case .anthropic:
                mergeAnthropic(json: json)
            case .openai, .openrouter, .custom:
                // OpenRouter can relay Anthropic-style or OpenAI-style usage fields.
                if json["message"]?["usage"] != nil || json["usage"]?["cache_creation_input_tokens"] != nil {
                    mergeAnthropic(json: json)
                } else if json["usageMetadata"] != nil {
                    mergeGemini(json: json)
                } else {
                    mergeOpenAI(json: json)
                }
            case .gemini:
                mergeGemini(json: json)
            }
        }

        private mutating func mergeAnthropic(json: JSONValue) {
            let usageObj = json["message"]?["usage"] ?? json["usage"]
            guard let usageObj else { return }
            if let v = intValue(usageObj["input_tokens"]) {
                rawInputTokens = max(rawInputTokens, v)
            }
            if let v = intValue(usageObj["cache_creation_input_tokens"]) {
                cacheCreationTokens = max(cacheCreationTokens, v)
            }
            if let v = intValue(usageObj["cache_read_input_tokens"]) {
                cacheReadTokens = max(cacheReadTokens, v)
            }
            if let v = intValue(usageObj["output_tokens"]) {
                outputTokens = max(outputTokens, v)
            }
        }

        private mutating func mergeOpenAI(json: JSONValue) {
            let usageObj = json["usage"] ?? json["response"]?["usage"]
            guard let usageObj else { return }

            if let prompt = intValue(usageObj["prompt_tokens"]) ?? intValue(usageObj["input_tokens"]) {
                rawInputTokens = max(rawInputTokens, prompt)
            }
            if let cached = intValue(usageObj["prompt_tokens_details"]?["cached_tokens"])
                ?? intValue(usageObj["input_tokens_details"]?["cached_tokens"])
                ?? intValue(usageObj["cache_read_input_tokens"])
                ?? intValue(usageObj["cached_tokens"])
            {
                cacheReadTokens = max(cacheReadTokens, cached)
            }
            if let created = intValue(usageObj["cache_creation_input_tokens"]) {
                cacheCreationTokens = max(cacheCreationTokens, created)
            }
            if let out = intValue(usageObj["completion_tokens"]) ?? intValue(usageObj["output_tokens"]) {
                outputTokens = max(outputTokens, out)
            }
        }

        private mutating func mergeGemini(json: JSONValue) {
            guard let meta = json["usageMetadata"] else { return }
            if let prompt = intValue(meta["promptTokenCount"]) {
                rawInputTokens = max(rawInputTokens, prompt)
            }
            if let cached = intValue(meta["cachedContentTokenCount"]) {
                cacheReadTokens = max(cacheReadTokens, cached)
            }
            if let out = intValue(meta["candidatesTokenCount"]) {
                outputTokens = max(outputTokens, out)
            }
        }
    }

    public static func extract(from data: Data, provider: ProviderKind, isSSE: Bool) -> ExtractedUsage {
        var acc = StreamAccumulator(provider: provider)
        acc.feed(data, isSSE: isSSE)
        return acc.finalize(isSSE: isSSE)
    }

    private static func intValue(_ json: JSONValue?) -> Int? {
        guard let json else { return nil }
        switch json {
        case .integer(let i):
            return Int(clamping: i)
        case .number(let d):
            return Int(d)
        default:
            return nil
        }
    }
}
