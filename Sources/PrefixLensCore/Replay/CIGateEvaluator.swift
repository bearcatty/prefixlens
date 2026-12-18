import Foundation

/// A single cache regression or waste violation flagged by `prefixlens ci-check`.
public struct CIViolation: Codable, Sendable, Equatable {
    public let traceID: UUID
    public let turnIndex: Int
    public let provider: ProviderKind
    public let model: String
    public let sessionKey: String
    public let rootCause: RootCause
    public let divergentJsonPath: String
    public let firstDivergentByteOffset: Int?
    public let beforeSnippet: String?
    public let afterSnippet: String?
    public let wastedUSD: Double
    public let fixSuggestion: String

    public init(
        traceID: UUID,
        turnIndex: Int,
        provider: ProviderKind,
        model: String,
        sessionKey: String,
        rootCause: RootCause,
        divergentJsonPath: String,
        firstDivergentByteOffset: Int?,
        beforeSnippet: String?,
        afterSnippet: String?,
        wastedUSD: Double,
        fixSuggestion: String
    ) {
        self.traceID = traceID
        self.turnIndex = turnIndex
        self.provider = provider
        self.model = model
        self.sessionKey = sessionKey
        self.rootCause = rootCause
        self.divergentJsonPath = divergentJsonPath
        self.firstDivergentByteOffset = firstDivergentByteOffset
        self.beforeSnippet = beforeSnippet
        self.afterSnippet = afterSnippet
        self.wastedUSD = wastedUSD
        self.fixSuggestion = fixSuggestion
    }
}

/// Complete pass/fail evaluation report for CI cache-hit-rate gating.
public struct CIGateReport: Codable, Sendable, Equatable {
    public let passed: Bool
    public let traceCount: Int
    public let actualHitRate: Double
    public let minHitRate: Double
    public let actualWastedUSD: Double
    public let maxWastedUSD: Double
    public let totalActualUSD: Double
    public let totalSavedUSD: Double
    public let failureReasons: [String]
    public let violations: [CIViolation]

    public init(
        passed: Bool,
        traceCount: Int,
        actualHitRate: Double,
        minHitRate: Double,
        actualWastedUSD: Double,
        maxWastedUSD: Double,
        totalActualUSD: Double,
        totalSavedUSD: Double,
        failureReasons: [String],
        violations: [CIViolation]
    ) {
        self.passed = passed
        self.traceCount = traceCount
        self.actualHitRate = actualHitRate
        self.minHitRate = minHitRate
        self.actualWastedUSD = actualWastedUSD
        self.maxWastedUSD = maxWastedUSD
        self.totalActualUSD = totalActualUSD
        self.totalSavedUSD = totalSavedUSD
        self.failureReasons = failureReasons
        self.violations = violations
    }
}

/// Evaluates prompt cache hit rate & wasted USD thresholds for CI/CD gating (`prefixlens ci-check`).
public enum CIGateEvaluator {

    public static func evaluate(
        traces: [TraceRecord],
        minHitRate: Double = 0.85,
        maxWastedUSD: Double = 0.50
    ) -> CIGateReport {
        guard !traces.isEmpty else {
            return CIGateReport(
                passed: false,
                traceCount: 0,
                actualHitRate: 0.0,
                minHitRate: minHitRate,
                actualWastedUSD: 0.0,
                maxWastedUSD: maxWastedUSD,
                totalActualUSD: 0.0,
                totalSavedUSD: 0.0,
                failureReasons: ["No traces found in input file."],
                violations: []
            )
        }

        let summary = TraceSummary(traces: traces)
        var violations: [CIViolation] = []

        for (idx, trace) in traces.enumerated() {
            if !trace.diff.rootCause.isHealthy || trace.cost.wastedUSD > 0.000001 {
                violations.append(CIViolation(
                    traceID: trace.id,
                    turnIndex: idx + 1,
                    provider: trace.provider,
                    model: trace.model,
                    sessionKey: trace.sessionKey,
                    rootCause: trace.diff.rootCause,
                    divergentJsonPath: trace.diff.divergentJsonPath ?? "prompt",
                    firstDivergentByteOffset: trace.diff.firstDivergentByteOffset,
                    beforeSnippet: trace.diff.beforeSnippet,
                    afterSnippet: trace.diff.afterSnippet,
                    wastedUSD: trace.cost.wastedUSD,
                    fixSuggestion: trace.diff.fixSuggestion
                ))
            }
        }

        var failureReasons: [String] = []
        if summary.overallHitRate + 1e-9 < minHitRate {
            failureReasons.append(String(
                format: "Cache hit rate %.1f%% is below minimum gate %.1f%%",
                summary.overallHitRate * 100.0,
                minHitRate * 100.0
            ))
        }
        if summary.totalWastedUSD - 1e-9 > maxWastedUSD {
            failureReasons.append(String(
                format: "Wasted USD $%.4f exceeds maximum gate $%.4f",
                summary.totalWastedUSD,
                maxWastedUSD
            ))
        }

        return CIGateReport(
            passed: failureReasons.isEmpty,
            traceCount: traces.count,
            actualHitRate: summary.overallHitRate,
            minHitRate: minHitRate,
            actualWastedUSD: summary.totalWastedUSD,
            maxWastedUSD: maxWastedUSD,
            totalActualUSD: summary.totalActualUSD,
            totalSavedUSD: summary.totalSavedUSD,
            failureReasons: failureReasons,
            violations: violations
        )
    }
}
