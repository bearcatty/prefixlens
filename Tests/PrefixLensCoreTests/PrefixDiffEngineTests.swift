import Foundation
import Testing
@testable import PrefixLensCore

@Suite("Prefix Byte-Diff Engine (All 7 RootCauses)")
struct PrefixDiffEngineTests {

    private func makeAnthropicPrompt(
        model: String = "claude-sonnet-4-20250514",
        systemText: String,
        tools: [(String, String)] = [
            ("t0", "desc0"), ("t1", "desc1"), ("t2", "desc2"),
            ("t3", "desc3"), ("t4", "desc4"), ("t5", "desc5")
        ],
        messages: [(String, String)],
        includeCacheControl: Bool = true,
        ttl: String? = nil,
        timestamp: Date = Date(timeIntervalSince1970: 1_765_700_000)
    ) throws -> CanonicalPrompt {
        var sysBlock: [String: Any] = ["type": "text", "text": systemText]
        if includeCacheControl {
            var cc: [String: Any] = ["type": "ephemeral"]
            if let ttl { cc["ttl"] = ttl }
            sysBlock["cache_control"] = cc
        }
        let toolObjs: [[String: Any]] = tools.map { name, desc in
            ["name": name, "description": desc, "input_schema": ["type": "object"]]
        }
        let msgObjs: [[String: Any]] = messages.map { ["role": $0.0, "content": $0.1] }
        let root: [String: Any] = [
            "model": model,
            "system": [sysBlock],
            "tools": toolObjs,
            "messages": msgObjs
        ]
        let data = try JSONSerialization.data(withJSONObject: root)
        return try #require(CanonicalPromptExtractor.extract(
            provider: .anthropic,
            requestPath: "/anthropic/v1/messages",
            body: data,
            headers: ["x-prefixlens-session": "unit-sess"],
            timestamp: timestamp
        ))
    }

    @Test("1. cacheHit on pure append turn")
    func detectsCacheHit() throws {
        let t0 = Date(timeIntervalSince1970: 1_765_700_000)
        let p1 = try makeAnthropicPrompt(systemText: String(repeating: "Rule ", count: 300), messages: [("user", "Turn 1")], timestamp: t0)
        let p2 = try makeAnthropicPrompt(systemText: String(repeating: "Rule ", count: 300), messages: [("user", "Turn 1"), ("assistant", "Ack"), ("user", "Turn 2")], timestamp: t0.addingTimeInterval(15))
        let usage = TokenUsage(provider: .anthropic, rawInputTokens: 40, cacheCreationTokens: 0, cacheReadTokens: 1500, outputTokens: 80)

        let diff = PrefixDiffEngine.diagnose(previous: p1, current: p2, usage: usage)
        #expect(diff.rootCause == .cacheHit)
        #expect(diff.firstDivergentByteOffset == nil)
        #expect(diff.sharedPrefixBytes == p1.canonicalBytes.count)
    }

    @Test("2. dynamicTimestampInSystem pinpoints system[0].text and exact byte offset")
    func detectsDynamicTimestampInSystem() throws {
        let baseSys = "You are a coding assistant.\nAlways write deterministic code.\n"
        let p1 = try makeAnthropicPrompt(systemText: baseSys + "Current time: 2026-12-14T13:40:00Z", messages: [("user", "Hi")])
        let p2 = try makeAnthropicPrompt(systemText: baseSys + "Current time: 2026-12-14T13:43:42Z", messages: [("user", "Hi"), ("assistant", "Ok")])
        let usage = TokenUsage(provider: .anthropic, rawInputTokens: 50, cacheCreationTokens: 1600, cacheReadTokens: 0, outputTokens: 100)

        let diff = PrefixDiffEngine.diagnose(previous: p1, current: p2, usage: usage)
        #expect(diff.rootCause == .dynamicTimestampInSystem)
        #expect(diff.divergentJsonPath == "system[0].text")
        let offset = try #require(diff.firstDivergentByteOffset)
        #expect(offset > 0 && offset < p1.canonicalBytes.count)
        #expect(diff.beforeSnippet?.contains("13:40:00Z") == true)
        #expect(diff.afterSnippet?.contains("13:43:42Z") == true)
    }

    @Test("3. toolOrderDrift pinpoints tools[4].name when tools reorder")
    func detectsToolOrderDrift() throws {
        let tools1 = [
            ("alpha", "d0"), ("beta", "d1"), ("gamma", "d2"),
            ("delta", "d3"), ("search_code", "d4"), ("write_patch", "d5")
        ]
        let tools2 = [
            ("alpha", "d0"), ("beta", "d1"), ("gamma", "d2"),
            ("delta", "d3"), ("write_patch", "d5"), ("search_code", "d4")
        ]
        let p1 = try makeAnthropicPrompt(systemText: "Static", tools: tools1, messages: [("user", "Go")])
        let p2 = try makeAnthropicPrompt(systemText: "Static", tools: tools2, messages: [("user", "Go")])
        let usage = TokenUsage(provider: .anthropic, rawInputTokens: 50, cacheCreationTokens: 1200, cacheReadTokens: 0, outputTokens: 50)

        let diff = PrefixDiffEngine.diagnose(previous: p1, current: p2, usage: usage)
        #expect(diff.rootCause == .toolOrderDrift)
        #expect(diff.divergentJsonPath == "tools[4].name")
        #expect(diff.beforeSnippet?.contains("search_code") == true)
        #expect(diff.afterSnippet?.contains("write_patch") == true)
    }

    @Test("4. midHistoryMutation pinpoints messages[2].content on edit and truncation")
    func detectsMidHistoryMutation() throws {
        let msgs1 = [
            ("user", "Step 0"),
            ("assistant", "Step 1"),
            ("user", "Original step 2 content"),
            ("assistant", "Step 3")
        ]
        let msgsEdited = [
            ("user", "Step 0"),
            ("assistant", "Step 1"),
            ("user", "Mutated step 2 content!"),
            ("assistant", "Step 3")
        ]
        let p1 = try makeAnthropicPrompt(systemText: "Static", messages: msgs1)
        let p2 = try makeAnthropicPrompt(systemText: "Static", messages: msgsEdited)
        let usage = TokenUsage(provider: .anthropic, rawInputTokens: 40, cacheCreationTokens: 1400, cacheReadTokens: 0, outputTokens: 60)

        let diffEdit = PrefixDiffEngine.diagnose(previous: p1, current: p2, usage: usage)
        #expect(diffEdit.rootCause == .midHistoryMutation)
        #expect(diffEdit.divergentJsonPath == "messages[2].content")
        #expect(diffEdit.firstDivergentByteOffset != nil)

        // Also test sliding-window truncation where tail turns were dropped
        let pTrunc = try makeAnthropicPrompt(systemText: "Static", messages: Array(msgs1.prefix(2)))
        let diffTrunc = PrefixDiffEngine.diagnose(previous: p1, current: pTrunc, usage: usage)
        #expect(diffTrunc.rootCause == .midHistoryMutation)
        #expect(diffTrunc.divergentJsonPath?.hasPrefix("messages[2]") == true)
    }

    @Test("5. missingCacheBreakpoint triggers when Anthropic prompt >1024 tokens lacks cache_control")
    func detectsMissingCacheBreakpoint() throws {
        let largeSystem = String(repeating: "Detailed architectural policy guideline number one. ", count: 140)
        let p1 = try makeAnthropicPrompt(systemText: largeSystem, messages: [("user", "Hello")], includeCacheControl: false)
        let p2 = try makeAnthropicPrompt(systemText: largeSystem, messages: [("user", "Hello"), ("assistant", "Hi")], includeCacheControl: false)
        let usage = TokenUsage(provider: .anthropic, rawInputTokens: 2100, cacheCreationTokens: 0, cacheReadTokens: 0, outputTokens: 90)

        let diff1 = PrefixDiffEngine.diagnose(previous: nil, current: p1, usage: usage)
        #expect(diff1.rootCause == .missingCacheBreakpoint)

        let diff2 = PrefixDiffEngine.diagnose(previous: p1, current: p2, usage: usage)
        #expect(diff2.rootCause == .missingCacheBreakpoint)
    }

    @Test("6. ttlExpired detects >5m idle gap and respects 1h TTL")
    func detectsTTLExpired() throws {
        let t0 = Date(timeIntervalSince1970: 1_765_700_000)
        let p1 = try makeAnthropicPrompt(systemText: String(repeating: "S ", count: 800), messages: [("user", "Q1")], timestamp: t0)
        let p2Expired = try makeAnthropicPrompt(systemText: String(repeating: "S ", count: 800), messages: [("user", "Q1"), ("assistant", "A1")], timestamp: t0.addingTimeInterval(360))
        let missUsage = TokenUsage(provider: .anthropic, rawInputTokens: 100, cacheCreationTokens: 1600, cacheReadTokens: 0, outputTokens: 40)

        let diffExpired = PrefixDiffEngine.diagnose(previous: p1, current: p2Expired, usage: missUsage)
        #expect(diffExpired.rootCause == .ttlExpired)

        // With 1h TTL (`ttl: "1h"`), 360s should NOT be classified as ttlExpired
        let p1LongTTL = try makeAnthropicPrompt(systemText: String(repeating: "S ", count: 800), messages: [("user", "Q1")], ttl: "1h", timestamp: t0)
        let hitUsage = TokenUsage(provider: .anthropic, rawInputTokens: 30, cacheCreationTokens: 0, cacheReadTokens: 1600, outputTokens: 40)
        let diffLong = PrefixDiffEngine.diagnose(previous: p1LongTTL, current: p2Expired, usage: hitUsage)
        #expect(diffLong.rootCause == .cacheHit)
    }

    @Test("7. modelOrSystemSwitch detects both model switching and full system replacement")
    func detectsModelOrSystemSwitch() throws {
        let p1 = try makeAnthropicPrompt(model: "claude-sonnet-4-20250514", systemText: "System Alpha: Python backend engineer.", messages: [("user", "Hi")])
        let pModelSwitch = try makeAnthropicPrompt(model: "claude-opus-4-20250514", systemText: "System Alpha: Python backend engineer.", messages: [("user", "Hi")])

        let diffModel = PrefixDiffEngine.diagnose(previous: p1, current: pModelSwitch, usage: nil)
        #expect(diffModel.rootCause == .modelOrSystemSwitch)
        #expect(diffModel.divergentJsonPath == "model")

        let pSystemSwitch = try makeAnthropicPrompt(
            model: "claude-sonnet-4-20250514",
            systemText: "Completely unrelated persona: legal contract auditor reviewing NDAs and IP clauses in Delaware jurisdiction.",
            messages: [("user", "Hi")]
        )
        let diffSystem = PrefixDiffEngine.diagnose(previous: p1, current: pSystemSwitch, usage: nil)
        #expect(diffSystem.rootCause == .modelOrSystemSwitch)
        #expect(diffSystem.divergentJsonPath == "system[0].text")
    }

    @Test("Multi-byte UTF-8 snippet extraction never produces invalid surrogate sequences")
    func utf8SnippetSafety() {
        let text = "前缀缓存分析系统🚀时间2026-12-14测试边界内容"
        let data = Data(text.utf8)
        for offset in 0..<data.count {
            let snippet = PrefixDiffEngine.extractUTF8Snippet(from: data, around: offset, radius: 7)
            #expect(!snippet.contains("\u{FFFD}"))
        }
    }
}
