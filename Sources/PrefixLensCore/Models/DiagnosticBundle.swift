import Foundation

/// Aggregated summary metrics across a set of captured traces.
public struct TraceSummary: Codable, Sendable, Equatable {
    public let totalRequests: Int
    public let totalPromptTokens: Int
    public let totalCacheReadTokens: Int
    public let totalCacheCreationTokens: Int
    public let totalOutputTokens: Int
    public let overallHitRate: Double
    public let totalActualUSD: Double
    public let totalSavedUSD: Double
    public let totalWastedUSD: Double
    public let rootCauseCounts: [String: Int]

    public init(traces: [TraceRecord]) {
        self.totalRequests = traces.count
        var promptSum = 0
        var readSum = 0
        var writeSum = 0
        var outSum = 0
        var actualSum = 0.0
        var savedSum = 0.0
        var wastedSum = 0.0
        var counts: [String: Int] = [:]

        for trace in traces {
            promptSum += trace.usage.totalPromptTokens
            readSum += trace.usage.cacheReadTokens
            writeSum += trace.usage.cacheCreationTokens
            outSum += trace.usage.outputTokens
            actualSum += trace.cost.actualUSD
            savedSum += trace.cost.savedUSD
            wastedSum += trace.cost.wastedUSD
            counts[trace.diff.rootCause.rawValue, default: 0] += 1
        }

        self.totalPromptTokens = promptSum
        self.totalCacheReadTokens = readSum
        self.totalCacheCreationTokens = writeSum
        self.totalOutputTokens = outSum
        self.overallHitRate = promptSum > 0 ? min(1.0, Double(readSum) / Double(promptSum)) : 0.0
        self.totalActualUSD = actualSum
        self.totalSavedUSD = savedSum
        self.totalWastedUSD = wastedSum
        self.rootCauseCounts = counts
    }
}

/// Redacted diagnostic bundle exported as `.prefixlens.json` for bug sharing or CI artifacts.
public struct DiagnosticBundle: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let exportedAt: Date
    public let summary: TraceSummary
    public let traces: [TraceRecord]

    public init(
        schemaVersion: Int = 1,
        exportedAt: Date = Date(),
        summary: TraceSummary,
        traces: [TraceRecord]
    ) {
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.summary = summary
        self.traces = traces
    }
}
