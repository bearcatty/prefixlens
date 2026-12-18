import Foundation

/// Generates a realistic 18-turn multi-provider demo dataset (`Claude Code`, `OpenAI Agent`, `Gemini`)
/// exercising all 7 `RootCause` categories through the real `CanonicalPromptExtractor`,
/// `PrefixDiffEngine`, and `CostCalculator`.
public enum DemoGenerator {

    @discardableResult
    public static func populateDemoDatabase(
        at databaseURL: URL = TraceStore.defaultDatabaseURL,
        reset: Bool = false
    ) async throws -> [TraceRecord] {
        let store = try TraceStore(databaseURL: databaseURL)
        if reset {
            try await store.deleteAll()
        }
        let traces = generate18TurnDemoTraces()
        try await store.insertBatch(traces)
        return traces
    }

    public static func generate18TurnDemoTraces(baseTime: Date = Date().addingTimeInterval(-3600)) -> [TraceRecord] {
        var allTraces: [TraceRecord] = []

        // 1. Claude Code session (8 turns): healthy, dynamicTimestampInSystem, toolOrderDrift, midHistoryMutation, ttlExpired
        allTraces.append(contentsOf: buildClaudeCodeSession(startTime: baseTime))

        // 2. OpenAI Agent session (6 turns): gpt-4.1 hits, toolOrderDrift, modelOrSystemSwitch -> gpt-5 hits
        allTraces.append(contentsOf: buildOpenAIAgentSession(startTime: baseTime.addingTimeInterval(900)))

        // 3. Unoptimized Anthropic bot (2 turns): missingCacheBreakpoint (>2,400 tokens without cache_control)
        allTraces.append(contentsOf: buildUnoptimizedAnthropicSession(startTime: baseTime.addingTimeInterval(1500)))

        // 4. Gemini 2.5 Pro code reviewer (2 turns): initial + cacheHit
        allTraces.append(contentsOf: buildGeminiSession(startTime: baseTime.addingTimeInterval(1800)))

        return allTraces
    }

    // MARK: - Session Builders

    private static func buildClaudeCodeSession(startTime: Date) -> [TraceRecord] {
        let session = "claude-code-repo-refactor"
        let model = "claude-sonnet-4-20250514"
        let staticSystemPrefix = """
        You are Claude Code, an autonomous systems software engineering agent operating inside a Swift 6 repository. \
        Follow strict modularity, zero-allocation hot paths, deterministic builds, and never introduce third-party dependencies.
        """ + String(repeating: " Always verify unit tests, concurrency isolation, and SQLite WAL invariants before concluding.", count: 14)

        let baseTools: [[String: Any]] = [
            makeTool(name: "bash_exec", description: "Execute sandboxed zsh command inside workspace."),
            makeTool(name: "edit_file", description: "Apply exact target-replacement patches to a source file."),
            makeTool(name: "glob_files", description: "List project paths matching a glob pattern."),
            makeTool(name: "grep_search", description: "Ripgrep regex search across repository sources."),
            makeTool(name: "read_file", description: "Read line range from a workspace file."),
            makeTool(name: "write_file", description: "Create or overwrite a workspace file safely.")
        ]
        var swappedTools = baseTools
        swappedTools.swapAt(3, 4) // Drift at tools[3].name / tools[4].name

        let baseMessages: [[String: Any]] = [
            ["role": "user", "content": "Audit PrefixLensCore HTTP chunked framing and add stress tests."],
            ["role": "assistant", "content": "Inspecting ReverseProxyServer.swift and HTTPTypes.swift first."],
            ["role": "user", "content": "Found chunked parser in HTTPTypes.swift. Check trailer edge cases."]
        ]

        var mutatedMessages = baseMessages
        mutatedMessages[1] = ["role": "assistant", "content": "[TRUNCATED SUMMARY OF EARLIER TOOL OUTPUT]"]

        struct TurnSpec {
            let offsetSeconds: TimeInterval
            let systemText: String
            let tools: [[String: Any]]
            let messages: [[String: Any]]
            let usage: TokenUsage
            let ttft: Double
        }

        let specs: [TurnSpec] = [
            // Turn 1: clean initial cache write
            TurnSpec(
                offsetSeconds: 0,
                systemText: staticSystemPrefix + "\nWorkspace: /Users/dev/prefixlens-mac\nCurrent UTC: 2026-12-14T10:00:00Z",
                tools: baseTools,
                messages: Array(baseMessages.prefix(1)),
                usage: TokenUsage(provider: .anthropic, rawInputTokens: 180, cacheCreationTokens: 4800, cacheReadTokens: 0, outputTokens: 210),
                ttft: 420
            ),
            // Turn 2: pure append -> Cache Hit
            TurnSpec(
                offsetSeconds: 18,
                systemText: staticSystemPrefix + "\nWorkspace: /Users/dev/prefixlens-mac\nCurrent UTC: 2026-12-14T10:00:00Z",
                tools: baseTools,
                messages: Array(baseMessages.prefix(2)),
                usage: TokenUsage(provider: .anthropic, rawInputTokens: 95, cacheCreationTokens: 0, cacheReadTokens: 4980, outputTokens: 260),
                ttft: 190
            ),
            // Turn 3: dynamic timestamp injected into system[0].text -> dynamicTimestampInSystem
            TurnSpec(
                offsetSeconds: 36,
                systemText: staticSystemPrefix + "\nWorkspace: /Users/dev/prefixlens-mac\nCurrent UTC: 2026-12-14T10:02:36Z",
                tools: baseTools,
                messages: baseMessages,
                usage: TokenUsage(provider: .anthropic, rawInputTokens: 120, cacheCreationTokens: 5250, cacheReadTokens: 0, outputTokens: 310),
                ttft: 510
            ),
            // Turn 4: timestamp stabilized (still matches Turn 3's stabilized? Wait: let's match Turn 3's string so Turn 4 hits!)
            TurnSpec(
                offsetSeconds: 52,
                systemText: staticSystemPrefix + "\nWorkspace: /Users/dev/prefixlens-mac\nCurrent UTC: 2026-12-14T10:02:36Z",
                tools: baseTools,
                messages: baseMessages + [["role": "assistant", "content": "Verified chunk trailer boundary handling."]],
                usage: TokenUsage(provider: .anthropic, rawInputTokens: 110, cacheCreationTokens: 0, cacheReadTokens: 5370, outputTokens: 180),
                ttft: 185
            ),
            // Turn 5: tools[3] & tools[4] reordered -> toolOrderDrift
            TurnSpec(
                offsetSeconds: 70,
                systemText: staticSystemPrefix + "\nWorkspace: /Users/dev/prefixlens-mac\nCurrent UTC: 2026-12-14T10:02:36Z",
                tools: swappedTools,
                messages: baseMessages + [
                    ["role": "assistant", "content": "Verified chunk trailer boundary handling."],
                    ["role": "user", "content": "Now write 1000-trace SQLite WAL stress benchmark."]
                ],
                usage: TokenUsage(provider: .anthropic, rawInputTokens: 140, cacheCreationTokens: 5480, cacheReadTokens: 0, outputTokens: 390),
                ttft: 530
            ),
            // Turn 6: tools remain stable -> Cache Hit
            TurnSpec(
                offsetSeconds: 95,
                systemText: staticSystemPrefix + "\nWorkspace: /Users/dev/prefixlens-mac\nCurrent UTC: 2026-12-14T10:02:36Z",
                tools: swappedTools,
                messages: baseMessages + [
                    ["role": "assistant", "content": "Verified chunk trailer boundary handling."],
                    ["role": "user", "content": "Now write 1000-trace SQLite WAL stress benchmark."],
                    ["role": "assistant", "content": "Running swift test on PrefixLensCoreTests..."]
                ],
                usage: TokenUsage(provider: .anthropic, rawInputTokens: 85, cacheCreationTokens: 0, cacheReadTokens: 5620, outputTokens: 245),
                ttft: 175
            ),
            // Turn 7: mid-history mutation (messages[1].content overwritten) -> midHistoryMutation
            TurnSpec(
                offsetSeconds: 120,
                systemText: staticSystemPrefix + "\nWorkspace: /Users/dev/prefixlens-mac\nCurrent UTC: 2026-12-14T10:02:36Z",
                tools: swappedTools,
                messages: mutatedMessages + [
                    ["role": "assistant", "content": "Verified chunk trailer boundary handling."],
                    ["role": "user", "content": "Now write 1000-trace SQLite WAL stress benchmark."],
                    ["role": "assistant", "content": "Running swift test on PrefixLensCoreTests..."],
                    ["role": "user", "content": "Report latency p99."]
                ],
                usage: TokenUsage(provider: .anthropic, rawInputTokens: 150, cacheCreationTokens: 5705, cacheReadTokens: 0, outputTokens: 270),
                ttft: 490
            ),
            // Turn 8: 7m20s idle gap (> 300s ephemeral TTL) with identical prefix -> ttlExpired
            TurnSpec(
                offsetSeconds: 560,
                systemText: staticSystemPrefix + "\nWorkspace: /Users/dev/prefixlens-mac\nCurrent UTC: 2026-12-14T10:02:36Z",
                tools: swappedTools,
                messages: mutatedMessages + [
                    ["role": "assistant", "content": "Verified chunk trailer boundary handling."],
                    ["role": "user", "content": "Now write 1000-trace SQLite WAL stress benchmark."],
                    ["role": "assistant", "content": "Running swift test on PrefixLensCoreTests..."],
                    ["role": "user", "content": "Report latency p99."],
                    ["role": "assistant", "content": "Benchmark completed in 84ms."]
                ],
                usage: TokenUsage(provider: .anthropic, rawInputTokens: 130, cacheCreationTokens: 5855, cacheReadTokens: 0, outputTokens: 195),
                ttft: 470
            )
        ]

        var traces: [TraceRecord] = []
        var prev: CanonicalPrompt?
        for spec in specs {
            let bodyObj: [String: Any] = [
                "model": model,
                "max_tokens": 1024,
                "system": [
                    ["type": "text", "text": spec.systemText, "cache_control": ["type": "ephemeral"]]
                ],
                "tools": spec.tools,
                "messages": spec.messages
            ]
            let body = (try? JSONSerialization.data(withJSONObject: bodyObj, options: [])) ?? Data()
            let ts = startTime.addingTimeInterval(spec.offsetSeconds)
            let prompt = CanonicalPromptExtractor.extract(
                provider: .anthropic,
                requestPath: "/anthropic/v1/messages",
                body: body,
                headers: ["x-prefixlens-session": session, "anthropic-version": "2023-06-01"],
                timestamp: ts
            )!
            let diff = PrefixDiffEngine.diagnose(previous: prev, current: prompt, usage: spec.usage)
            let cost = CostCalculator.calculate(
                usage: spec.usage,
                model: model,
                rootCause: diff.rootCause,
                expectedCacheableTokens: prev?.estimatedTokens ?? prompt.estimatedTokens
            )
            traces.append(TraceRecord(
                timestamp: ts,
                provider: .anthropic,
                model: model,
                sessionKey: session,
                httpMethod: "POST",
                requestPath: "/anthropic/v1/messages",
                statusCode: 200,
                isStreaming: true,
                ttftMs: spec.ttft,
                latencyMs: spec.ttft + 620,
                usage: spec.usage,
                cost: cost,
                diff: diff,
                canonicalPrompt: prompt,
                sanitizedHeaders: ["anthropic-version": "2023-06-01"]
            ))
            prev = prompt
        }
        return traces
    }

    private static func buildOpenAIAgentSession(startTime: Date) -> [TraceRecord] {
        let session = "openai-research-agent"
        let sysPrompt = "You are a senior SRE diagnosing multi-region Kubernetes packet drops and BGP flaps. "
            + String(repeating: "Inspect pod DNS latency, conntrack table saturation, and NAT port exhaustion systematically.", count: 18)

        let toolsA: [[String: Any]] = [
            ["type": "function", "function": ["name": "kubectl_logs", "description": "Fetch pod logs"]],
            ["type": "function", "function": ["name": "prom_query", "description": "Execute PromQL range query"]],
            ["type": "function", "function": ["name": "trace_dns", "description": "Inspect CoreDNS upstream timeouts"]]
        ]
        let toolsB: [[String: Any]] = [toolsA[0], toolsA[2], toolsA[1]]

        let baseMsgs: [[String: Any]] = [
            ["role": "system", "content": sysPrompt],
            ["role": "user", "content": "us-east-1 checkout pods show sporadic 504s."]
        ]

        struct OAITurn {
            let offset: TimeInterval
            let model: String
            let tools: [[String: Any]]
            let msgs: [[String: Any]]
            let usage: TokenUsage
        }

        let turns: [OAITurn] = [
            OAITurn(
                offset: 0,
                model: "gpt-4.1",
                tools: toolsA,
                msgs: baseMsgs,
                usage: TokenUsage(provider: .openai, rawInputTokens: 3600, cacheReadTokens: 0, outputTokens: 190)
            ),
            OAITurn(
                offset: 12,
                model: "gpt-4.1",
                tools: toolsA,
                msgs: baseMsgs + [["role": "assistant", "content": "Querying CoreDNS p99 latency."]],
                usage: TokenUsage(provider: .openai, rawInputTokens: 3820, cacheReadTokens: 3584, outputTokens: 210)
            ),
            OAITurn(
                offset: 24,
                model: "gpt-4.1",
                tools: toolsB,
                msgs: baseMsgs + [
                    ["role": "assistant", "content": "Querying CoreDNS p99 latency."],
                    ["role": "user", "content": "Check conntrack utilization on worker nodes."]
                ],
                usage: TokenUsage(provider: .openai, rawInputTokens: 3950, cacheReadTokens: 0, outputTokens: 240)
            ),
            // Model switch mid-session: gpt-4.1 -> gpt-5
            OAITurn(
                offset: 40,
                model: "gpt-5",
                tools: toolsB,
                msgs: baseMsgs + [
                    ["role": "assistant", "content": "Querying CoreDNS p99 latency."],
                    ["role": "user", "content": "Check conntrack utilization on worker nodes."],
                    ["role": "assistant", "content": "Conntrack utilization is 94% on node-7."]
                ],
                usage: TokenUsage(provider: .openai, rawInputTokens: 4120, cacheReadTokens: 0, outputTokens: 280)
            ),
            OAITurn(
                offset: 55,
                model: "gpt-5",
                tools: toolsB,
                msgs: baseMsgs + [
                    ["role": "assistant", "content": "Querying CoreDNS p99 latency."],
                    ["role": "user", "content": "Check conntrack utilization on worker nodes."],
                    ["role": "assistant", "content": "Conntrack utilization is 94% on node-7."],
                    ["role": "user", "content": "Draft sysctl nf_conntrack_max patch."]
                ],
                usage: TokenUsage(provider: .openai, rawInputTokens: 4340, cacheReadTokens: 4096, outputTokens: 320)
            ),
            OAITurn(
                offset: 70,
                model: "gpt-5",
                tools: toolsB,
                msgs: baseMsgs + [
                    ["role": "assistant", "content": "Querying CoreDNS p99 latency."],
                    ["role": "user", "content": "Check conntrack utilization on worker nodes."],
                    ["role": "assistant", "content": "Conntrack utilization is 94% on node-7."],
                    ["role": "user", "content": "Draft sysctl nf_conntrack_max patch."],
                    ["role": "assistant", "content": "Prepared DaemonSet patch with net.netfilter.nf_conntrack_max=524288."]
                ],
                usage: TokenUsage(provider: .openai, rawInputTokens: 4600, cacheReadTokens: 4352, outputTokens: 175)
            )
        ]

        var traces: [TraceRecord] = []
        var prev: CanonicalPrompt?
        for t in turns {
            let bodyObj: [String: Any] = [
                "model": t.model,
                "prompt_cache_key": session,
                "tools": t.tools,
                "messages": t.msgs
            ]
            let body = (try? JSONSerialization.data(withJSONObject: bodyObj, options: [])) ?? Data()
            let ts = startTime.addingTimeInterval(t.offset)
            let prompt = CanonicalPromptExtractor.extract(
                provider: .openai,
                requestPath: "/openai/v1/chat/completions",
                body: body,
                headers: ["x-prefixlens-session": session],
                timestamp: ts
            )!
            let diff = PrefixDiffEngine.diagnose(previous: prev, current: prompt, usage: t.usage)
            let cost = CostCalculator.calculate(
                usage: t.usage,
                model: t.model,
                rootCause: diff.rootCause,
                expectedCacheableTokens: prev?.estimatedTokens ?? prompt.estimatedTokens
            )
            traces.append(TraceRecord(
                timestamp: ts,
                provider: .openai,
                model: t.model,
                sessionKey: session,
                httpMethod: "POST",
                requestPath: "/openai/v1/chat/completions",
                statusCode: 200,
                isStreaming: true,
                ttftMs: t.usage.cacheReadTokens > 0 ? 160 : 380,
                latencyMs: 850,
                usage: t.usage,
                cost: cost,
                diff: diff,
                canonicalPrompt: prompt
            ))
            prev = prompt
        }
        return traces
    }

    private static func buildUnoptimizedAnthropicSession(startTime: Date) -> [TraceRecord] {
        let session = "anthropic-unoptimized-support-bot"
        let model = "claude-3-7-sonnet-20250219"
        let bigSystem = String(repeating: "Company billing & refund policy handbook section: verify invoice ID, check seat count, confirm prorated credit rules. ", count: 65)

        var traces: [TraceRecord] = []
        var prev: CanonicalPrompt?

        for idx in 0..<2 {
            var msgs: [[String: Any]] = [["role": "user", "content": "Customer asks for prorated annual seat downgrade."]]
            if idx == 1 {
                msgs.append(["role": "assistant", "content": "Checking subscription renewal cycle."])
                msgs.append(["role": "user", "content": "Confirm refund amount for 4 unused seats."])
            }
            // Deliberately omits `cache_control` despite > 2,000 tokens
            let bodyObj: [String: Any] = [
                "model": model,
                "max_tokens": 512,
                "system": [["type": "text", "text": bigSystem]],
                "messages": msgs
            ]
            let body = (try? JSONSerialization.data(withJSONObject: bodyObj, options: [])) ?? Data()
            let ts = startTime.addingTimeInterval(Double(idx * 15))
            let usage = TokenUsage(
                provider: .anthropic,
                rawInputTokens: 2450 + idx * 140,
                cacheCreationTokens: 0,
                cacheReadTokens: 0,
                outputTokens: 165
            )
            let prompt = CanonicalPromptExtractor.extract(
                provider: .anthropic,
                requestPath: "/anthropic/v1/messages",
                body: body,
                headers: ["x-prefixlens-session": session],
                timestamp: ts
            )!
            let diff = PrefixDiffEngine.diagnose(previous: prev, current: prompt, usage: usage)
            let cost = CostCalculator.calculate(
                usage: usage,
                model: model,
                rootCause: diff.rootCause,
                expectedCacheableTokens: diff.expectedCacheableTokens > 0 ? diff.expectedCacheableTokens : prompt.estimatedTokens
            )
            traces.append(TraceRecord(
                timestamp: ts,
                provider: .anthropic,
                model: model,
                sessionKey: session,
                httpMethod: "POST",
                requestPath: "/anthropic/v1/messages",
                statusCode: 200,
                isStreaming: true,
                ttftMs: 410,
                latencyMs: 920,
                usage: usage,
                cost: cost,
                diff: diff,
                canonicalPrompt: prompt
            ))
            prev = prompt
        }
        return traces
    }

    private static func buildGeminiSession(startTime: Date) -> [TraceRecord] {
        let session = "gemini-code-reviewer"
        let model = "gemini-2.5-pro"
        let sysText = String(repeating: "Review Swift 6 strict concurrency sendability, actor isolation, and SQLite WAL safety invariants. ", count: 48)

        var traces: [TraceRecord] = []
        var prev: CanonicalPrompt?

        for idx in 0..<2 {
            var contents: [[String: Any]] = [
                ["role": "user", "parts": [["text": "Review ReverseProxyServer.swift for actor reentrancy."]]]
            ]
            if idx == 1 {
                contents.append(["role": "model", "parts": [["text": "Checked StreamTaskState lock scope; no blocking inside lock."]]])
                contents.append(["role": "user", "parts": [["text": "Verify NWConnection disconnect cleanup as well."]]])
            }
            let bodyObj: [String: Any] = [
                "systemInstruction": ["parts": [["text": sysText]]],
                "contents": contents
            ]
            let body = (try? JSONSerialization.data(withJSONObject: bodyObj, options: [])) ?? Data()
            let ts = startTime.addingTimeInterval(Double(idx * 20))
            let usage = idx == 0
                ? TokenUsage(provider: .gemini, rawInputTokens: 5200, cacheReadTokens: 0, outputTokens: 210)
                : TokenUsage(provider: .gemini, rawInputTokens: 5450, cacheReadTokens: 5120, outputTokens: 195)

            let prompt = CanonicalPromptExtractor.extract(
                provider: .gemini,
                requestPath: "/gemini/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse",
                body: body,
                headers: ["x-prefixlens-session": session],
                timestamp: ts
            )!
            let diff = PrefixDiffEngine.diagnose(previous: prev, current: prompt, usage: usage)
            let cost = CostCalculator.calculate(
                usage: usage,
                model: model,
                rootCause: diff.rootCause,
                expectedCacheableTokens: prev?.estimatedTokens ?? prompt.estimatedTokens
            )
            traces.append(TraceRecord(
                timestamp: ts,
                provider: .gemini,
                model: model,
                sessionKey: session,
                httpMethod: "POST",
                requestPath: "/gemini/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse",
                statusCode: 200,
                isStreaming: true,
                ttftMs: idx == 0 ? 390 : 145,
                latencyMs: 780,
                usage: usage,
                cost: cost,
                diff: diff,
                canonicalPrompt: prompt
            ))
            prev = prompt
        }
        return traces
    }

    private static func makeTool(name: String, description: String) -> [String: Any] {
        [
            "name": name,
            "description": description + String(repeating: " Deterministic schema validation enforced.", count: 8),
            "input_schema": [
                "type": "object",
                "properties": [
                    "path": ["type": "string"],
                    "pattern": ["type": "string"]
                ]
            ]
        ]
    }
}
