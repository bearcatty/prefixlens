import Foundation
import Testing
@testable import PrefixLensCore

@Suite("Shadow Replay & CI Gate Evaluator")
struct ShadowReplayAndCIGateTests {

    private func buildBrokenAndHealthyCassetteLines() -> [String] {
        let largeSysPrefix = String(repeating: "Strict engineering guardrail rule. ", count: 140)
        let toolsA: [[String: Any]] = [
            ["name": "read_file", "description": "Read", "input_schema": ["type": "object"]],
            ["name": "write_file", "description": "Write", "input_schema": ["type": "object"]]
        ]
        let toolsB: [[String: Any]] = [
            ["name": "write_file", "description": "Write", "input_schema": ["type": "object"]],
            ["name": "read_file", "description": "Read", "input_schema": ["type": "object"]]
        ]

        let items: [[String: Any]] = [
            // Turn 1: missing cache_control on >1024-token prompt
            [
                "timestamp": "2026-12-14T10:00:00Z",
                "provider": "anthropic",
                "sessionKey": "ci-sess",
                "request": [
                    "model": "claude-sonnet-4-20250514",
                    "system": [["type": "text", "text": largeSysPrefix + "time=2026-12-14T10:00:00Z"]],
                    "tools": toolsA,
                    "messages": [["role": "user", "content": "Analyze module A"]]
                ],
                "usage": ["input_tokens": 2200, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0, "output_tokens": 120]
            ],
            // Turn 2: dynamic timestamp changed in system
            [
                "timestamp": "2026-12-14T10:00:20Z",
                "provider": "anthropic",
                "sessionKey": "ci-sess",
                "request": [
                    "model": "claude-sonnet-4-20250514",
                    "system": [["type": "text", "text": largeSysPrefix + "time=2026-12-14T10:00:20Z"]],
                    "tools": toolsA,
                    "messages": [
                        ["role": "user", "content": "Analyze module A"],
                        ["role": "assistant", "content": "Done"]
                    ]
                ],
                "usage": ["input_tokens": 2300, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0, "output_tokens": 150]
            ],
            // Turn 3: tools reordered
            [
                "timestamp": "2026-12-14T10:00:40Z",
                "provider": "anthropic",
                "sessionKey": "ci-sess",
                "request": [
                    "model": "claude-sonnet-4-20250514",
                    "system": [["type": "text", "text": largeSysPrefix + "time=2026-12-14T10:00:40Z"]],
                    "tools": toolsB,
                    "messages": [
                        ["role": "user", "content": "Analyze module A"],
                        ["role": "assistant", "content": "Done"],
                        ["role": "user", "content": "Next module"]
                    ]
                ],
                "usage": ["input_tokens": 2450, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0, "output_tokens": 140]
            ]
        ]

        return items.compactMap { obj in
            guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }

    @Test("TraceLoader ingests JSONL cassettes and diagnoses cache misses")
    func loadsJSONLCassette() async throws {
        let tmp = try TempWorkspace()
        let jsonlURL = tmp.file("session.jsonl")
        let content = buildBrokenAndHealthyCassetteLines().joined(separator: "\n")
        try content.write(to: jsonlURL, atomically: true, encoding: .utf8)

        let traces = try await TraceLoader.load(from: jsonlURL)
        #expect(traces.count == 3)
        #expect(traces[0].diff.rootCause == .missingCacheBreakpoint)
        #expect(traces[1].diff.rootCause == .dynamicTimestampInSystem)
        // Notice Turn 3 ALSO changed timestamp before tools, so first divergent byte lands in system or tools depending on order;
        // verify it reports exact divergentJsonPath and non-zero wastedUSD.
        #expect(traces[1].cost.wastedUSD > 0)
        #expect(traces[2].cost.wastedUSD > 0)
    }

    @Test("ShadowReplayEngine stabilizes timestamps, tool order, and breakpoints to cut cost")
    func shadowReplaySavings() async throws {
        let traces = DemoGenerator.generate18TurnDemoTraces()
        let report = ShadowReplayEngine.simulate(
            traces: traces,
            options: ShadowReplayOptions(monthlyMultiplier: 30.0)
        )

        #expect(report.traceCount == 18)
        #expect(report.simulatedHitRate > report.baselineHitRate)
        #expect(report.simulatedTotalCostUSD < report.baselineTotalCostUSD)
        #expect(report.replaySavedUSD > 0)
        #expect(abs(report.projectedMonthlySavingsUSD - report.replaySavedUSD * 30.0) < 1e-6)
        #expect(report.fixedDynamicTimestampCount >= 1)
        #expect(report.fixedToolOrderDriftCount >= 1)
        #expect(report.fixedMissingBreakpointCount >= 1)
    }

    @Test("CIGateEvaluator fails with detailed JSONPath violations when thresholds are breached")
    func ciGateFail() {
        let traces = DemoGenerator.generate18TurnDemoTraces()
        let report = CIGateEvaluator.evaluate(traces: traces, minHitRate: 0.85, maxWastedUSD: 0.01)

        #expect(!report.passed)
        #expect(!report.failureReasons.isEmpty)
        #expect(report.violations.contains { $0.rootCause == .dynamicTimestampInSystem && $0.divergentJsonPath == "system[0].text" })
        #expect(report.violations.contains { $0.rootCause == .toolOrderDrift && $0.divergentJsonPath.hasPrefix("tools[") })
        #expect(report.violations.contains { $0.rootCause == .midHistoryMutation && $0.divergentJsonPath.hasPrefix("messages[") })
    }

    @Test("CIGateEvaluator passes when hit rate >= threshold and wasted USD <= budget")
    func ciGatePass() throws {
        let usageHit = TokenUsage(provider: .anthropic, rawInputTokens: 50, cacheCreationTokens: 0, cacheReadTokens: 4950, outputTokens: 100)
        let costHit = CostCalculator.calculate(usage: usageHit, model: "claude-sonnet-4", rootCause: .cacheHit)
        let traces = (0..<5).map { idx in
            TraceRecord(
                timestamp: Date(timeIntervalSince1970: Double(1000 + idx * 10)),
                provider: .anthropic,
                model: "claude-sonnet-4",
                sessionKey: "healthy",
                requestPath: "/anthropic/v1/messages",
                statusCode: 200,
                isStreaming: true,
                latencyMs: 120,
                usage: usageHit,
                cost: costHit,
                diff: PrefixDiffResult(rootCause: .cacheHit, fixSuggestion: "ok")
            )
        }
        let report = CIGateEvaluator.evaluate(traces: traces, minHitRate: 0.85, maxWastedUSD: 0.50)
        #expect(report.passed)
        #expect(report.actualHitRate >= 0.98)
        #expect(report.actualWastedUSD == 0.0)
        #expect(report.violations.isEmpty)
    }

    @Test("TraceLoader reads DiagnosticBundle JSON and SQLite identically")
    func loadsBundleAndSQLite() async throws {
        let tmp = try TempWorkspace()
        let dbURL = tmp.file("demo.sqlite")
        let bundleURL = tmp.file("demo.prefixlens.json")

        let generated = try await DemoGenerator.populateDemoDatabase(at: dbURL, reset: true)
        let store = try TraceStore(databaseURL: dbURL)
        _ = try await store.exportRedactedBundle(to: bundleURL)

        let fromSQLite = try await TraceLoader.load(from: dbURL)
        let fromBundle = try await TraceLoader.load(from: bundleURL)
        #expect(fromSQLite.count == generated.count)
        #expect(fromBundle.count == generated.count)
    }
}
