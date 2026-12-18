import Foundation
import Testing
@testable import PrefixLensCore

@Suite("1,000-Trace Stress Benchmark")
struct StressBenchmarkTests {

    @Test("Extracts, byte-diffs, stores in SQLite WAL, replays, and CI-gates 1,000 traces under performance budget")
    func thousandTraceBenchmark() async throws {
        let tmp = try TempWorkspace()
        let dbURL = tmp.file("stress1000.sqlite")
        let store = try TraceStore(databaseURL: dbURL)

        let baseSystem = String(repeating: "Enterprise deterministic prompt caching policy. ", count: 60)
        let toolsPayload: [[String: Any]] = (0..<6).map { idx in
            ["name": "tool_\(idx)", "description": "Tool \(idx) description", "input_schema": ["type": "object"]]
        }

        let startAll = DispatchTime.now().uptimeNanoseconds
        var prevBySession: [String: CanonicalPrompt] = [:]
        var batch: [TraceRecord] = []
        batch.reserveCapacity(1_000)

        for i in 0..<1_000 {
            let sessionIndex = i % 20
            let turnInSession = i / 20
            let sessionKey = "bench-session-\(sessionIndex)"
            let ts = Date(timeIntervalSince1970: 1_765_700_000 + Double(i))

            // Inject periodic timestamp miss every 15th turn to stress diff classifier too
            let sysSuffix = (turnInSession % 15 == 7) ? "\nnow=2026-12-14T12:00:0\(turnInSession % 10)Z" : "\nstatic=true"
            let bodyObj: [String: Any] = [
                "model": "claude-sonnet-4-20250514",
                "system": [["type": "text", "text": baseSystem + sysSuffix, "cache_control": ["type": "ephemeral"]]],
                "tools": toolsPayload,
                "messages": [
                    ["role": "user", "content": "Initial query for session \(sessionIndex)"],
                    ["role": "assistant", "content": "Turn response \(turnInSession)"]
                ]
            ]
            let body = try JSONSerialization.data(withJSONObject: bodyObj, options: [])
            let prompt = try #require(CanonicalPromptExtractor.extract(
                provider: .anthropic,
                requestPath: "/anthropic/v1/messages",
                body: body,
                headers: ["x-prefixlens-session": sessionKey],
                timestamp: ts
            ))

            let prev = prevBySession[sessionKey]
            let isMiss = (turnInSession % 15 == 7)
            let usage = TokenUsage(
                provider: .anthropic,
                rawInputTokens: 60,
                cacheCreationTokens: isMiss ? 2200 : 0,
                cacheReadTokens: isMiss ? 0 : 2200,
                outputTokens: 110
            )
            let diff = PrefixDiffEngine.diagnose(previous: prev, current: prompt, usage: usage)
            let cost = CostCalculator.calculate(
                usage: usage,
                model: "claude-sonnet-4-20250514",
                rootCause: diff.rootCause,
                expectedCacheableTokens: prev?.estimatedTokens ?? 2200
            )
            prevBySession[sessionKey] = prompt

            batch.append(TraceRecord(
                timestamp: ts,
                provider: .anthropic,
                model: "claude-sonnet-4-20250514",
                sessionKey: sessionKey,
                requestPath: "/anthropic/v1/messages",
                statusCode: 200,
                isStreaming: true,
                ttftMs: isMiss ? 410 : 155,
                latencyMs: 650,
                usage: usage,
                cost: cost,
                diff: diff,
                canonicalPrompt: prompt
            ))
        }

        let afterDiffNano = DispatchTime.now().uptimeNanoseconds
        try await store.insertBatch(batch)
        let afterInsertNano = DispatchTime.now().uptimeNanoseconds

        let loaded = try await store.fetchTraces(ascending: true)
        #expect(loaded.count == 1_000)

        let replay = ShadowReplayEngine.simulate(traces: loaded)
        let ciReport = CIGateEvaluator.evaluate(traces: loaded, minHitRate: 0.50, maxWastedUSD: 10.0)
        let endAll = DispatchTime.now().uptimeNanoseconds

        let diffMs = Double(afterDiffNano - startAll) / 1_000_000.0
        let sqliteMs = Double(afterInsertNano - afterDiffNano) / 1_000_000.0
        let totalMs = Double(endAll - startAll) / 1_000_000.0

        print("[StressBenchmark 1,000 traces] diff+extract=\(String(format: "%.1f", diffMs))ms sqlite_wal_batch=\(String(format: "%.1f", sqliteMs))ms total_pipeline=\(String(format: "%.1f", totalMs))ms replay_hit=\(String(format: "%.1f", replay.simulatedHitRate * 100))%")

        #expect(replay.traceCount == 1_000)
        #expect(ciReport.traceCount == 1_000)
        #expect(totalMs < 10_000.0, "1,000-trace stress pipeline exceeded 10s budget: \(totalMs)ms")
    }

    @Test("Handles 5MB prompt extraction, byte-level diff, SQLite WAL persistence, and 2,000-trace load within budget")
    func fiveMBPromptAndTwoThousandTraceStress() async throws {
        let tmp = try TempWorkspace()
        let dbURL = tmp.file("stress_5mb_2000.sqlite")
        let store = try TraceStore(databaseURL: dbURL)

        // 1. 5MB Prompt Stress Test (two consecutive 5MB turns with divergence at ~2.5MB)
        let halfChunk = String(repeating: "Deterministic enterprise codebase context block for prompt cache analysis. ", count: 35_000) // ~2.6MB
        let fiveMBPrefixA = halfChunk + "\nTIMESTAMP=2026-12-14T10:00:00Z\n" + halfChunk
        let fiveMBPrefixB = halfChunk + "\nTIMESTAMP=2026-12-14T10:05:12Z\n" + halfChunk
        #expect(fiveMBPrefixA.utf8.count > 5_000_000)

        let bodyA = try JSONSerialization.data(withJSONObject: [
            "model": "claude-sonnet-4-20250514",
            "system": [["type": "text", "text": fiveMBPrefixA, "cache_control": ["type": "ephemeral"]]],
            "messages": [["role": "user", "content": "Summarize architecture"]]
        ])
        let bodyB = try JSONSerialization.data(withJSONObject: [
            "model": "claude-sonnet-4-20250514",
            "system": [["type": "text", "text": fiveMBPrefixB, "cache_control": ["type": "ephemeral"]]],
            "messages": [["role": "user", "content": "Summarize architecture"], ["role": "assistant", "content": "Done"], ["role": "user", "content": "Next step"]]
        ])

        let t0 = DispatchTime.now().uptimeNanoseconds
        let promptA = try #require(CanonicalPromptExtractor.extract(
            provider: .anthropic,
            requestPath: "/anthropic/v1/messages",
            body: bodyA,
            headers: ["x-prefixlens-session": "huge-5mb-session"],
            timestamp: Date(timeIntervalSince1970: 1_765_800_000)
        ))
        let promptB = try #require(CanonicalPromptExtractor.extract(
            provider: .anthropic,
            requestPath: "/anthropic/v1/messages",
            body: bodyB,
            headers: ["x-prefixlens-session": "huge-5mb-session"],
            timestamp: Date(timeIntervalSince1970: 1_765_800_030)
        ))
        let t1 = DispatchTime.now().uptimeNanoseconds

        let diff5MB = PrefixDiffEngine.diagnose(
            previous: promptA,
            current: promptB,
            usage: TokenUsage(provider: .anthropic, rawInputTokens: 50, cacheCreationTokens: 1_250_000, cacheReadTokens: 0, outputTokens: 100)
        )
        let t2 = DispatchTime.now().uptimeNanoseconds

        #expect(diff5MB.rootCause == .dynamicTimestampInSystem)
        #expect((diff5MB.firstDivergentByteOffset ?? 0) > 2_500_000)
        #expect(diff5MB.divergentJsonPath == "system[0].text")

        let extract5MBMs = Double(t1 - t0) / 1_000_000.0
        let diff5MBMs = Double(t2 - t1) / 1_000_000.0

        // 2. 2,000-Trace SQLite WAL Batch Insert + Full Load Stress
        let baseSystem = String(repeating: "Compact static system prompt policy. ", count: 20)
        var batch: [TraceRecord] = []
        batch.reserveCapacity(2_000)
        let t2kStart = DispatchTime.now().uptimeNanoseconds

        let sampleBody = try JSONSerialization.data(withJSONObject: [
            "model": "claude-sonnet-4-20250514",
            "system": [["type": "text", "text": baseSystem, "cache_control": ["type": "ephemeral"]]],
            "messages": [["role": "user", "content": "ping"]]
        ])
        let basePrompt = try #require(CanonicalPromptExtractor.extract(
            provider: .anthropic,
            requestPath: "/anthropic/v1/messages",
            body: sampleBody
        ))

        for i in 0..<2_000 {
            let isMiss = (i % 10 == 3)
            let usage = TokenUsage(
                provider: .anthropic,
                rawInputTokens: 40,
                cacheCreationTokens: isMiss ? 2_000 : 0,
                cacheReadTokens: isMiss ? 0 : 2_000,
                outputTokens: 80
            )
            let cause: RootCause = isMiss ? .dynamicTimestampInSystem : .cacheHit
            let cost = CostCalculator.calculate(usage: usage, model: "claude-sonnet-4-20250514", rootCause: cause, expectedCacheableTokens: 2_000)
            batch.append(TraceRecord(
                timestamp: Date(timeIntervalSince1970: 1_765_800_100 + Double(i)),
                provider: .anthropic,
                model: "claude-sonnet-4-20250514",
                sessionKey: "stress-2k-session-\(i % 25)",
                requestPath: "/anthropic/v1/messages",
                statusCode: 200,
                isStreaming: true,
                ttftMs: isMiss ? 390 : 120,
                latencyMs: 520,
                usage: usage,
                cost: cost,
                diff: PrefixDiffResult(rootCause: cause, fixSuggestion: "ok"),
                canonicalPrompt: basePrompt
            ))
        }

        try await store.insertBatch(batch)
        let t2kInserted = DispatchTime.now().uptimeNanoseconds
        let loaded = try await store.fetchTraces(ascending: true)
        let t2kLoaded = DispatchTime.now().uptimeNanoseconds

        #expect(loaded.count == 2_000)
        let insert2kMs = Double(t2kInserted - t2kStart) / 1_000_000.0
        let load2kMs = Double(t2kLoaded - t2kInserted) / 1_000_000.0

        print("[StressBenchmark 5MB+2,000] 5MB_extract=\(String(format: "%.1f", extract5MBMs))ms 5MB_diff=\(String(format: "%.1f", diff5MBMs))ms 2k_insert=\(String(format: "%.1f", insert2kMs))ms 2k_load=\(String(format: "%.1f", load2kMs))ms")

        #expect(extract5MBMs < 3_000.0, "5MB prompt extraction too slow: \(extract5MBMs)ms")
        #expect(diff5MBMs < 1_000.0, "5MB prompt diff too slow: \(diff5MBMs)ms")
        #expect(load2kMs < 3_000.0, "2,000-trace SQLite load too slow: \(load2kMs)ms")
    }
}
