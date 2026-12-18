import Foundation
import Testing
@testable import PrefixLensCore

@Suite("Canonical Prompt Extractor")
struct CanonicalExtractorTests {

    @Test("Extracts Anthropic system blocks, cache_control TTLs, tools, and messages")
    func anthropicExtraction() throws {
        let json: [String: Any] = [
            "model": "claude-sonnet-4-20250514",
            "metadata": ["user_id": "sess-alpha"],
            "system": [
                ["type": "text", "text": "Static instructions", "cache_control": ["type": "ephemeral", "ttl": "1h"]]
            ],
            "tools": [
                ["name": "read_file", "description": "Read disk file", "cache_control": ["type": "ephemeral"]]
            ],
            "messages": [
                ["role": "user", "content": "Hello world"]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let prompt = try #require(CanonicalPromptExtractor.extract(
            provider: .anthropic,
            requestPath: "/anthropic/v1/messages",
            body: data
        ))
        #expect(prompt.model == "claude-sonnet-4-20250514")
        #expect(prompt.sessionKey == "sess-alpha")
        #expect(prompt.systemSegments.count == 1)
        #expect(prompt.toolSegments.count == 1)
        #expect(prompt.messageSegments.count == 1)
        #expect(prompt.cacheBreakpoints.count == 2)
        #expect(prompt.usesOneHourCacheTTL)
    }

    @Test("Extracts OpenAI Chat Completions leading developer/system role and Responses API")
    func openAIExtraction() throws {
        let chatJSON: [String: Any] = [
            "model": "gpt-4.1",
            "prompt_cache_key": "repo-fix-9",
            "tools": [["type": "function", "function": ["name": "search", "description": "Find symbols"]]],
            "messages": [
                ["role": "developer", "content": "Be concise."],
                ["role": "user", "content": "Trace bug"]
            ]
        ]
        let chatData = try JSONSerialization.data(withJSONObject: chatJSON)
        let chatPrompt = try #require(CanonicalPromptExtractor.extract(
            provider: .openai,
            requestPath: "/openai/v1/chat/completions",
            body: chatData
        ))
        #expect(chatPrompt.sessionKey == "repo-fix-9")
        #expect(chatPrompt.systemSegments.first?.jsonPath == "messages[0]")
        #expect(chatPrompt.toolSegments.first?.subRole == "search")
        #expect(chatPrompt.messageSegments.first?.jsonPath == "messages[1]")

        let respJSON: [String: Any] = [
            "model": "gpt-5",
            "instructions": "Verify strict types.",
            "input": [["role": "user", "content": "Check File.swift"]]
        ]
        let respData = try JSONSerialization.data(withJSONObject: respJSON)
        let respPrompt = try #require(CanonicalPromptExtractor.extract(
            provider: .openai,
            requestPath: "/openai/v1/responses",
            body: respData
        ))
        #expect(respPrompt.systemSegments.first?.jsonPath == "instructions")
        #expect(respPrompt.messageSegments.first?.jsonPath == "input[0]")
    }

    @Test("Extracts Gemini systemInstruction, functionDeclarations, contents, and URL model")
    func geminiExtraction() throws {
        let json: [String: Any] = [
            "systemInstruction": ["parts": [["text": "You review Swift concurrency."]]],
            "tools": [["functionDeclarations": [["name": "inspect", "description": "Inspect AST"]]]],
            "contents": [["role": "user", "parts": [["text": "Audit actor"]]]]
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let prompt = try #require(CanonicalPromptExtractor.extract(
            provider: .gemini,
            requestPath: "/gemini/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse",
            body: data
        ))
        #expect(prompt.model == "gemini-2.5-pro")
        #expect(prompt.systemSegments.first?.jsonPath == "systemInstruction.parts[0]")
        #expect(prompt.toolSegments.first?.jsonPath == "tools[0].functionDeclarations[0]")
        #expect(prompt.messageSegments.first?.jsonPath == "contents[0]")
    }

    @Test("Canonical serialization is deterministic across JSON object key permutations")
    func deterministicKeyOrdering() throws {
        let bodyA = Data(#"{"model":"gpt-4.1","messages":[{"content":"hi","role":"user"}],"tools":[{"type":"function","function":{"parameters":{"b":2,"a":1},"name":"fn"}}]}"#.utf8)
        let bodyB = Data(#"{"tools":[{"function":{"name":"fn","parameters":{"a":1,"b":2}},"type":"function"}],"messages":[{"role":"user","content":"hi"}],"model":"gpt-4.1"}"#.utf8)

        let pA = try #require(CanonicalPromptExtractor.extract(provider: .openai, requestPath: "/openai/v1/chat/completions", body: bodyA))
        let pB = try #require(CanonicalPromptExtractor.extract(provider: .openai, requestPath: "/openai/v1/chat/completions", body: bodyB))
        #expect(pA.canonicalBytes == pB.canonicalBytes)
    }
}
