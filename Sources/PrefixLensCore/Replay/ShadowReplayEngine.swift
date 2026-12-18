import Foundation

public struct ShadowReplayOptions: Sendable {
    public let sortToolsDeterministically: Bool
    public let stripDynamicTimestamps: Bool
    public let injectMissingBreakpoints: Bool
    public let monthlyMultiplier: Double?

    public init(
        sortToolsDeterministically: Bool = true,
        stripDynamicTimestamps: Bool = true,
        injectMissingBreakpoints: Bool = true,
        monthlyMultiplier: Double? = nil
    ) {
        self.sortToolsDeterministically = sortToolsDeterministically
        self.stripDynamicTimestamps = stripDynamicTimestamps
        self.injectMissingBreakpoints = injectMissingBreakpoints
        self.monthlyMultiplier = monthlyMultiplier
    }
}

public struct ShadowReplayTurnResult: Codable, Sendable, Equatable {
    public let traceID: UUID
    public let sessionKey: String
    public let model: String
    public let originalRootCause: RootCause
    public let simulatedRootCause: RootCause
    public let originalCostUSD: Double
    public let simulatedCostUSD: Double
    public let savedUSD: Double
    public let appliedOptimizations: [String]

    public init(
        traceID: UUID,
        sessionKey: String,
        model: String,
        originalRootCause: RootCause,
        simulatedRootCause: RootCause,
        originalCostUSD: Double,
        simulatedCostUSD: Double,
        savedUSD: Double,
        appliedOptimizations: [String]
    ) {
        self.traceID = traceID
        self.sessionKey = sessionKey
        self.model = model
        self.originalRootCause = originalRootCause
        self.simulatedRootCause = simulatedRootCause
        self.originalCostUSD = originalCostUSD
        self.simulatedCostUSD = simulatedCostUSD
        self.savedUSD = savedUSD
        self.appliedOptimizations = appliedOptimizations
    }
}

public struct ShadowReplayReport: Codable, Sendable, Equatable {
    public let traceCount: Int
    public let baselineHitRate: Double
    public let simulatedHitRate: Double
    public let baselineTotalCostUSD: Double
    public let simulatedTotalCostUSD: Double
    public let baselineWastedUSD: Double
    public let simulatedWastedUSD: Double
    public let replaySavedUSD: Double
    public let projectedMonthlySavingsUSD: Double
    public let monthlyMultiplierUsed: Double
    public let fixedDynamicTimestampCount: Int
    public let fixedToolOrderDriftCount: Int
    public let fixedMissingBreakpointCount: Int
    public let turns: [ShadowReplayTurnResult]

    public init(
        traceCount: Int,
        baselineHitRate: Double,
        simulatedHitRate: Double,
        baselineTotalCostUSD: Double,
        simulatedTotalCostUSD: Double,
        baselineWastedUSD: Double,
        simulatedWastedUSD: Double,
        replaySavedUSD: Double,
        projectedMonthlySavingsUSD: Double,
        monthlyMultiplierUsed: Double,
        fixedDynamicTimestampCount: Int,
        fixedToolOrderDriftCount: Int,
        fixedMissingBreakpointCount: Int,
        turns: [ShadowReplayTurnResult]
    ) {
        self.traceCount = traceCount
        self.baselineHitRate = baselineHitRate
        self.simulatedHitRate = simulatedHitRate
        self.baselineTotalCostUSD = baselineTotalCostUSD
        self.simulatedTotalCostUSD = simulatedTotalCostUSD
        self.baselineWastedUSD = baselineWastedUSD
        self.simulatedWastedUSD = simulatedWastedUSD
        self.replaySavedUSD = replaySavedUSD
        self.projectedMonthlySavingsUSD = projectedMonthlySavingsUSD
        self.monthlyMultiplierUsed = monthlyMultiplierUsed
        self.fixedDynamicTimestampCount = fixedDynamicTimestampCount
        self.fixedToolOrderDriftCount = fixedToolOrderDriftCount
        self.fixedMissingBreakpointCount = fixedMissingBreakpointCount
        self.turns = turns
    }
}

/// Offline simulator replaying captured traces after deterministic stabilization:
/// 1) Strip dynamic timestamps/UUIDs from system prompts
/// 2) Canonical sort `tools[]` by name
/// 3) Inject missing `cache_control` breakpoints on >1024-token static prefixes
public enum ShadowReplayEngine {

    private static let systemVolatilePatterns: [(NSRegularExpression, String)] = {
        let specs = [
            (#"\b20\d{2}[-/]\d{2}[-/]\d{2}(?:[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?)?\b"#, "[TIMESTAMP]"),
            (#"\b\d{2}:\d{2}:\d{2}(?:\.\d+)?\b"#, "[TIME]"),
            (#"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"#, "[UUID]"),
            (#"\b1[6-9]\d{8}(?:\d{3})?\b"#, "[EPOCH]"),
            (#"(?i)((?:request_id|trace_id|nonce|session_nonce)\s*[:=]\s*)[A-Za-z0-9_.:-]{4,}"#, "$1[NONCE]")
        ]
        return specs.compactMap { p, rep in
            (try? NSRegularExpression(pattern: p)).map { ($0, rep) }
        }
    }()

    public static func simulate(
        traces: [TraceRecord],
        options: ShadowReplayOptions = ShadowReplayOptions()
    ) -> ShadowReplayReport {
        let ordered = traces.sorted { $0.timestamp < $1.timestamp }

        var previousOptimizedBySession: [String: CanonicalPrompt] = [:]
        var turnResults: [ShadowReplayTurnResult] = []

        var baselinePromptTokens = 0
        var baselineCacheReadTokens = 0
        var baselineTotalCost = 0.0
        var baselineWasted = 0.0

        var simCacheReadTokens = 0
        var simTotalCost = 0.0
        var simWasted = 0.0

        var fixedTimestamps = 0
        var fixedToolOrders = 0
        var fixedBreakpoints = 0

        for trace in ordered {
            baselinePromptTokens += trace.usage.totalPromptTokens
            baselineCacheReadTokens += trace.usage.cacheReadTokens
            baselineTotalCost += trace.cost.actualUSD
            baselineWasted += trace.cost.wastedUSD

            let sessionBucket = "\(trace.provider.rawValue)|\(trace.sessionKey)"
            let prevOpt = previousOptimizedBySession[sessionBucket]

            var applied: [String] = []
            let optimizedPrompt: CanonicalPrompt?
            if let rawPrompt = trace.canonicalPrompt {
                optimizedPrompt = optimizePrompt(
                    rawPrompt,
                    options: options,
                    appliedOptimizations: &applied
                )
            } else {
                optimizedPrompt = nil
            }

            let simUsage: TokenUsage
            let simCause: RootCause

            if let optPrompt = optimizedPrompt {
                // Evaluate canonical diff on the stabilized prompts without old broken usage blocking hit detection.
                let structuralDiff = PrefixDiffEngine.diagnose(previous: prevOpt, current: optPrompt, usage: nil)
                simCause = structuralDiff.rootCause
                previousOptimizedBySession[sessionBucket] = optPrompt

                simUsage = simulateTokenUsage(
                    originalTrace: trace,
                    prevOptimized: prevOpt,
                    currentOptimized: optPrompt,
                    simulatedCause: simCause,
                    injectBreakpoints: options.injectMissingBreakpoints
                )
            } else {
                // Fallback when CanonicalPrompt blob isn't available (e.g. legacy JSONL without full request body).
                (simCause, simUsage) = simulateFallbackWithoutPrompt(trace: trace, options: options, applied: &applied)
            }

            if trace.diff.rootCause == .dynamicTimestampInSystem && simCause == .cacheHit {
                fixedTimestamps += 1
            } else if trace.diff.rootCause == .toolOrderDrift && simCause == .cacheHit {
                fixedToolOrders += 1
            } else if trace.diff.rootCause == .missingCacheBreakpoint && simCause == .cacheHit {
                fixedBreakpoints += 1
            }

            let expectedTokens = prevOpt?.estimatedTokens ?? trace.diff.expectedCacheableTokens
            let simCost = CostCalculator.calculate(
                usage: simUsage,
                model: trace.model,
                rootCause: simCause,
                expectedCacheableTokens: expectedTokens,
                usesOneHourCacheTTL: optimizedPrompt?.usesOneHourCacheTTL ?? false
            )

            simCacheReadTokens += simUsage.cacheReadTokens
            simTotalCost += simCost.actualUSD
            simWasted += simCost.wastedUSD

            turnResults.append(ShadowReplayTurnResult(
                traceID: trace.id,
                sessionKey: trace.sessionKey,
                model: trace.model,
                originalRootCause: trace.diff.rootCause,
                simulatedRootCause: simCause,
                originalCostUSD: trace.cost.actualUSD,
                simulatedCostUSD: simCost.actualUSD,
                savedUSD: max(0.0, trace.cost.actualUSD - simCost.actualUSD),
                appliedOptimizations: applied
            ))
        }

        let baselineHitRate = baselinePromptTokens > 0
            ? min(1.0, Double(baselineCacheReadTokens) / Double(baselinePromptTokens))
            : 0.0
        let simHitRate = baselinePromptTokens > 0
            ? min(1.0, Double(simCacheReadTokens) / Double(baselinePromptTokens))
            : 0.0

        let replaySaved = max(0.0, baselineTotalCost - simTotalCost)

        let multiplier: Double
        if let explicit = options.monthlyMultiplier {
            multiplier = max(1.0, explicit)
        } else if let first = ordered.first?.timestamp, let last = ordered.last?.timestamp {
            let spanDays = last.timeIntervalSince(first) / 86_400.0
            multiplier = spanDays >= 1.0 ? (30.0 / spanDays) : 30.0
        } else {
            multiplier = 30.0
        }

        return ShadowReplayReport(
            traceCount: ordered.count,
            baselineHitRate: baselineHitRate,
            simulatedHitRate: simHitRate,
            baselineTotalCostUSD: baselineTotalCost,
            simulatedTotalCostUSD: simTotalCost,
            baselineWastedUSD: baselineWasted,
            simulatedWastedUSD: simWasted,
            replaySavedUSD: replaySaved,
            projectedMonthlySavingsUSD: replaySaved * multiplier,
            monthlyMultiplierUsed: multiplier,
            fixedDynamicTimestampCount: fixedTimestamps,
            fixedToolOrderDriftCount: fixedToolOrders,
            fixedMissingBreakpointCount: fixedBreakpoints,
            turns: turnResults
        )
    }

    // MARK: - Optimization Passes

    private static func optimizePrompt(
        _ prompt: CanonicalPrompt,
        options: ShadowReplayOptions,
        appliedOptimizations: inout [String]
    ) -> CanonicalPrompt {
        var systemSegments = prompt.systemSegments
        var toolSegments = prompt.toolSegments
        let messageSegments = prompt.messageSegments
        var breakpoints = prompt.cacheBreakpoints

        if options.stripDynamicTimestamps {
            var changed = false
            systemSegments = systemSegments.map { seg in
                let scrubbed = scrubJSONValue(seg.value, changed: &changed)
                return CanonicalSegment(
                    role: seg.role,
                    jsonPath: seg.jsonPath,
                    subRole: seg.subRole,
                    value: scrubbed,
                    hasCacheControl: seg.hasCacheControl,
                    cacheTTL: seg.cacheTTL,
                    estimatedTokens: seg.estimatedTokens
                )
            }
            if changed {
                appliedOptimizations.append("strip_dynamic_timestamps")
            }
        }

        if options.sortToolsDeterministically && toolSegments.count > 1 {
            let originalNames = toolSegments.map { $0.subRole ?? $0.jsonPath }
            let sorted = toolSegments.sorted { lhs, rhs in
                let lName = lhs.subRole ?? ""
                let rName = rhs.subRole ?? ""
                if lName != rName { return lName < rName }
                return lhs.value.plainTextSummary < rhs.value.plainTextSummary
            }
            let sortedNames = sorted.map { $0.subRole ?? $0.jsonPath }
            if originalNames != sortedNames {
                appliedOptimizations.append("sort_tools_canonically")
            }
            toolSegments = sorted.enumerated().map { idx, seg in
                CanonicalSegment(
                    role: .tools,
                    jsonPath: "tools[\(idx)]",
                    subRole: seg.subRole,
                    value: seg.value,
                    hasCacheControl: seg.hasCacheControl,
                    cacheTTL: seg.cacheTTL,
                    estimatedTokens: seg.estimatedTokens
                )
            }
        }

        if options.injectMissingBreakpoints,
           prompt.provider == .anthropic,
           breakpoints.isEmpty,
           prompt.estimatedTokens > prompt.provider.minimumCacheableTokens
        {
            let targetPath: String
            if let lastToolIdx = toolSegments.indices.last {
                let seg = toolSegments[lastToolIdx]
                toolSegments[lastToolIdx] = CanonicalSegment(
                    role: seg.role,
                    jsonPath: seg.jsonPath,
                    subRole: seg.subRole,
                    value: seg.value,
                    hasCacheControl: true,
                    cacheTTL: "5m",
                    estimatedTokens: seg.estimatedTokens
                )
                targetPath = "\(seg.jsonPath).cache_control"
            } else if let lastSysIdx = systemSegments.indices.last {
                let seg = systemSegments[lastSysIdx]
                systemSegments[lastSysIdx] = CanonicalSegment(
                    role: seg.role,
                    jsonPath: seg.jsonPath,
                    subRole: seg.subRole,
                    value: seg.value,
                    hasCacheControl: true,
                    cacheTTL: "5m",
                    estimatedTokens: seg.estimatedTokens
                )
                targetPath = "\(seg.jsonPath).cache_control"
            } else {
                targetPath = "system[0].cache_control"
            }
            breakpoints.append(CacheBreakpoint(path: targetPath, type: "ephemeral", ttl: nil))
            appliedOptimizations.append("inject_cache_control")
        }

        let combined = systemSegments + toolSegments + messageSegments
        return CanonicalPromptExtractor.rebuildPrompt(
            from: prompt,
            segments: combined,
            breakpoints: breakpoints
        )
    }

    private static func scrubJSONValue(_ value: JSONValue, changed: inout Bool) -> JSONValue {
        switch value {
        case .string(let s):
            var result = s
            for (regex, replacement) in systemVolatilePatterns {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                let replaced = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: replacement)
                if replaced != result {
                    changed = true
                    result = replaced
                }
            }
            return .string(result)
        case .array(let arr):
            return .array(arr.map { scrubJSONValue($0, changed: &changed) })
        case .object(let pairs):
            return .object(pairs.map { ($0.0, scrubJSONValue($0.1, changed: &changed)) })
        default:
            return value
        }
    }

    private static func simulateTokenUsage(
        originalTrace: TraceRecord,
        prevOptimized: CanonicalPrompt?,
        currentOptimized: CanonicalPrompt,
        simulatedCause: RootCause,
        injectBreakpoints: Bool
    ) -> TokenUsage {
        let totalPrompt = originalTrace.usage.totalPromptTokens
        let output = originalTrace.usage.outputTokens

        // If the original turn already hit cache cleanly and stayed healthy, preserve original metrics.
        if originalTrace.diff.rootCause == .cacheHit && simulatedCause == .cacheHit {
            if originalTrace.usage.cacheReadTokens > 0 || prevOptimized == nil {
                return originalTrace.usage
            }
        }

        guard let prevOpt = prevOptimized else {
            // Turn 1 of a session: if we injected cache_control on Anthropic, prime the static prefix into cache.
            if injectBreakpoints,
               originalTrace.provider == .anthropic,
               originalTrace.diff.rootCause == .missingCacheBreakpoint,
               simulatedCause == .cacheHit
            {
                let staticPrefix = min(
                    totalPrompt,
                    max(0, currentOptimized.systemSegments.reduce(0) { $0 + $1.estimatedTokens }
                        + currentOptimized.toolSegments.reduce(0) { $0 + $1.estimatedTokens })
                )
                let writeTokens = staticPrefix > 0 ? staticPrefix : max(0, totalPrompt - 128)
                let uncached = max(0, totalPrompt - writeTokens)
                return TokenUsage(
                    provider: originalTrace.provider,
                    rawInputTokens: uncached,
                    cacheCreationTokens: writeTokens,
                    cacheReadTokens: 0,
                    outputTokens: output
                )
            }
            return originalTrace.usage
        }

        if simulatedCause == .cacheHit {
            // Recover prefix tokens from prior turn (or static prefix if total tokens were larger).
            let prevRatio = prevOpt.canonicalBytes.count > 0 && currentOptimized.canonicalBytes.count > 0
                ? min(1.0, Double(prevOpt.canonicalBytes.count) / Double(currentOptimized.canonicalBytes.count))
                : 0.85
            let estimatedReusable = Int((Double(totalPrompt) * prevRatio).rounded())
            let newCacheRead = max(originalTrace.usage.cacheReadTokens, min(totalPrompt, estimatedReusable))
            let remainderUncached = max(0, totalPrompt - newCacheRead)

            switch originalTrace.provider {
            case .anthropic:
                return TokenUsage(
                    provider: .anthropic,
                    rawInputTokens: remainderUncached,
                    cacheCreationTokens: 0,
                    cacheReadTokens: newCacheRead,
                    outputTokens: output
                )
            case .openai, .gemini, .openrouter, .custom:
                return TokenUsage(
                    provider: originalTrace.provider,
                    rawInputTokens: totalPrompt,
                    cacheCreationTokens: 0,
                    cacheReadTokens: newCacheRead,
                    outputTokens: output
                )
            }
        }

        // Unfixed cause (e.g. midHistoryMutation, ttlExpired, modelOrSystemSwitch)
        return originalTrace.usage
    }

    private static func simulateFallbackWithoutPrompt(
        trace: TraceRecord,
        options: ShadowReplayOptions,
        applied: inout [String]
    ) -> (RootCause, TokenUsage) {
        let fixable =
            (trace.diff.rootCause == .dynamicTimestampInSystem && options.stripDynamicTimestamps) ||
            (trace.diff.rootCause == .toolOrderDrift && options.sortToolsDeterministically) ||
            (trace.diff.rootCause == .missingCacheBreakpoint && options.injectMissingBreakpoints)

        guard fixable else {
            return (trace.diff.rootCause, trace.usage)
        }
        applied.append("simulated_\(trace.diff.rootCause.rawValue)_fix")
        let total = trace.usage.totalPromptTokens
        let reusable = trace.diff.expectedCacheableTokens > 0
            ? min(total, trace.diff.expectedCacheableTokens)
            : Int(Double(total) * 0.85)
        let uncached = max(0, total - reusable)
        let usage = TokenUsage(
            provider: trace.provider,
            rawInputTokens: trace.provider == .anthropic ? uncached : total,
            cacheCreationTokens: 0,
            cacheReadTokens: reusable,
            outputTokens: trace.usage.outputTokens
        )
        return (.cacheHit, usage)
    }
}
