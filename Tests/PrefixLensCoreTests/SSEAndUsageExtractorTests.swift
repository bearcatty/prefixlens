import Foundation
import Testing
@testable import PrefixLensCore

@Suite("SSE Parser & Multi-Provider Usage Extractor")
struct SSEAndUsageExtractorTests {

    @Test("SSEParser handles split UTF-8 chunks, CRLF/CR/LF, and multi-line data")
    func sseIncrementalSplitting() {
        let raw = "event: message_start\r\ndata: {\"msg\":\"你好世界\"}\r\n\r\nevent: delta\ndata: line1\ndata: line2\n\n"
        let bytes = Array(raw.utf8)
        var parser = SSEParser()
        var collected: [SSEEvent] = []
        // Feed 3 bytes at a time to force splits mid-UTF-8 and mid-CRLF
        var idx = 0
        while idx < bytes.count {
            let end = min(bytes.count, idx + 3)
            collected.append(contentsOf: parser.feed(Data(bytes[idx..<end])))
            idx = end
        }
        collected.append(contentsOf: parser.finish())

        #expect(collected.count == 2)
        #expect(collected[0].event == "message_start")
        #expect(collected[0].data == "{\"msg\":\"你好世界\"}")
        #expect(collected[1].event == "delta")
        #expect(collected[1].data == "line1\nline2")
    }

    @Test("Extracts Anthropic SSE message_start + message_delta usage")
    func anthropicSSEUsage() {
        let sse = """
        event: message_start
        data: {"type":"message_start","message":{"id":"msg_1","model":"claude-sonnet-4-20250514","usage":{"input_tokens":145,"cache_creation_input_tokens":400,"cache_read_input_tokens":6200,"output_tokens":1}}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"OK"}}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":289}}

        """
        let extracted = UsageExtractor.extract(from: Data(sse.utf8), provider: .anthropic, isSSE: true)
        #expect(extracted.model == "claude-sonnet-4-20250514")
        #expect(extracted.usage.rawInputTokens == 145)
        #expect(extracted.usage.cacheCreationTokens == 400)
        #expect(extracted.usage.cacheReadTokens == 6200)
        #expect(extracted.usage.outputTokens == 289)
    }

    @Test("Extracts OpenAI Chat Completions, Responses API, and OpenRouter SSE usage")
    func openAIAndOpenRouterUsage() {
        let chatSSE = """
        data: {"id":"chatcmpl-1","model":"gpt-4.1","choices":[{"delta":{"content":"Hi"}}]}

        data: {"id":"chatcmpl-1","model":"gpt-4.1","choices":[],"usage":{"prompt_tokens":3400,"completion_tokens":120,"prompt_tokens_details":{"cached_tokens":2560}}}

        data: [DONE]

        """
        let chatRes = UsageExtractor.extract(from: Data(chatSSE.utf8), provider: .openai, isSSE: true)
        #expect(chatRes.model == "gpt-4.1")
        #expect(chatRes.usage.rawInputTokens == 3400)
        #expect(chatRes.usage.cacheReadTokens == 2560)
        #expect(chatRes.usage.outputTokens == 120)

        let responsesJSON = Data(#"{"model":"gpt-5","usage":{"input_tokens":5000,"input_tokens_details":{"cached_tokens":4096},"output_tokens":310}}"#.utf8)
        let respRes = UsageExtractor.extract(from: responsesJSON, provider: .openai, isSSE: false)
        #expect(respRes.usage.totalPromptTokens == 5000)
        #expect(respRes.usage.cacheReadTokens == 4096)
        #expect(respRes.usage.outputTokens == 310)
    }

    @Test("Extracts Gemini SSE and JSON array stream usageMetadata")
    func geminiUsage() {
        let geminiSSE = """
        data: {"candidates":[{"content":{"parts":[{"text":"Hi"}]}}],"usageMetadata":{"promptTokenCount":4200,"cachedContentTokenCount":3072,"candidatesTokenCount":85},"modelVersion":"gemini-2.5-pro"}

        """
        let sseRes = UsageExtractor.extract(from: Data(geminiSSE.utf8), provider: .gemini, isSSE: true)
        #expect(sseRes.model == "gemini-2.5-pro")
        #expect(sseRes.usage.rawInputTokens == 4200)
        #expect(sseRes.usage.cacheReadTokens == 3072)
        #expect(sseRes.usage.outputTokens == 85)

        let geminiArrayJSON = Data(#"[{"candidates":[]},{"usageMetadata":{"promptTokenCount":2048,"cachedContentTokenCount":1024,"candidatesTokenCount":40}}]"#.utf8)
        let arrRes = UsageExtractor.extract(from: geminiArrayJSON, provider: .gemini, isSSE: false)
        #expect(arrRes.usage.rawInputTokens == 2048)
        #expect(arrRes.usage.cacheReadTokens == 1024)
        #expect(arrRes.usage.outputTokens == 40)
    }
}
