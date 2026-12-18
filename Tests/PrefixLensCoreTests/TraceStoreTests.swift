import Foundation
import Testing
@testable import PrefixLensCore

@Suite("SQLite WAL Store & Concurrency")
struct TraceStoreTests {

    @Test("Opens SQLite with PRAGMA journal_mode=WAL enabled")
    func verifiesWALMode() async throws {
        let tmp = try TempWorkspace()
        let store = try TraceStore(databaseURL: tmp.file("wal.sqlite"))
        let mode = try await store.journalMode()
        #expect(mode.lowercased() == "wal")
    }

    @Test("Handles concurrent WAL reads and writes across parallel tasks without SQLITE_BUSY")
    func concurrentWALReadsAndWrites() async throws {
        let tmp = try TempWorkspace()
        let dbURL = tmp.file("concurrent.sqlite")
        let writerStore = try TraceStore(databaseURL: dbURL)
        let readerStore = try TraceStore(databaseURL: dbURL)

        let sampleUsage = TokenUsage(provider: .anthropic, rawInputTokens: 100, cacheReadTokens: 900, outputTokens: 50)
        let sampleCost = CostCalculator.calculate(usage: sampleUsage, model: "claude-sonnet-4", rootCause: .cacheHit)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for worker in 0..<4 {
                group.addTask {
                    for i in 0..<25 {
                        let trace = TraceRecord(
                            timestamp: Date().addingTimeInterval(Double(worker * 25 + i)),
                            provider: .anthropic,
                            model: "claude-sonnet-4",
                            sessionKey: "worker-\(worker)",
                            requestPath: "/anthropic/v1/messages",
                            statusCode: 200,
                            isStreaming: true,
                            latencyMs: 25.0,
                            usage: sampleUsage,
                            cost: sampleCost,
                            diff: PrefixDiffResult(rootCause: .cacheHit, fixSuggestion: "ok")
                        )
                        try await writerStore.insert(trace)
                    }
                }
            }
            for _ in 0..<4 {
                group.addTask {
                    for _ in 0..<15 {
                        _ = try await readerStore.fetchTraces(limit: 20, ascending: false)
                    }
                }
            }
            try await group.waitForAll()
        }

        let total = try await readerStore.count()
        #expect(total == 100)
    }

    @Test("previousPrompt finds prior turn across same model and detects model switches")
    func previousPromptLookup() async throws {
        let tmp = try TempWorkspace()
        let store = try TraceStore(databaseURL: tmp.file("lookup.sqlite"))

        let body = Data(#"{"model":"claude-sonnet-4","system":"Sys","messages":[{"role":"user","content":"Hi"}]}"#.utf8)
        let p1 = try #require(CanonicalPromptExtractor.extract(
            provider: .anthropic,
            requestPath: "/anthropic/v1/messages",
            body: body,
            headers: ["x-prefixlens-session": "s-lookup"],
            timestamp: Date(timeIntervalSince1970: 1000)
        ))
        let trace = TraceRecord(
            timestamp: Date(timeIntervalSince1970: 1000),
            provider: .anthropic,
            model: "claude-sonnet-4",
            sessionKey: "s-lookup",
            requestPath: "/anthropic/v1/messages",
            statusCode: 200,
            isStreaming: false,
            latencyMs: 10,
            usage: TokenUsage(provider: .anthropic, rawInputTokens: 10),
            cost: CostCalculator.calculate(usage: TokenUsage(provider: .anthropic, rawInputTokens: 10), model: "claude-sonnet-4", rootCause: .cacheHit),
            diff: PrefixDiffResult(rootCause: .cacheHit, fixSuggestion: "ok"),
            canonicalPrompt: p1
        )
        try await store.insert(trace)

        let sameModelPrev = try await store.previousPrompt(provider: .anthropic, model: "claude-sonnet-4", sessionKey: "s-lookup")
        #expect(sameModelPrev?.model == "claude-sonnet-4")

        let switchedModelPrev = try await store.previousPrompt(provider: .anthropic, model: "claude-opus-4", sessionKey: "s-lookup")
        #expect(switchedModelPrev?.model == "claude-sonnet-4")
    }
}
