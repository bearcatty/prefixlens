import Foundation
import PrefixLensCore

enum ANSIColor: String {
    case reset = "\u{001B}[0m"
    case bold = "\u{001B}[1m"
    case dim = "\u{001B}[2m"
    case red = "\u{001B}[31m"
    case green = "\u{001B}[32m"
    case yellow = "\u{001B}[33m"
    case blue = "\u{001B}[34m"
    case cyan = "\u{001B}[36m"
}

struct TerminalFormatter: Sendable {
    let useColor: Bool

    init(noColorFlag: Bool = false) {
        let envNoColor = ProcessInfo.processInfo.environment["NO_COLOR"] != nil
        self.useColor = !noColorFlag && !envNoColor && isatty(STDOUT_FILENO) != 0
    }

    init(forceColor: Bool) {
        self.useColor = forceColor
    }

    func paint(_ text: String, _ colors: ANSIColor...) -> String {
        guard useColor else { return text }
        let prefix = colors.map(\.rawValue).joined()
        return "\(prefix)\(text)\(ANSIColor.reset.rawValue)"
    }

    func formatProxyBanner(host: String, port: UInt16, dbPath: String, upstream: URL?) -> String {
        var lines: [String] = []
        lines.append(paint("PrefixLens Zero-MITM Reverse Proxy", .bold, .cyan) + "  " + paint("v\(CLICommands.version) (MIT)", .dim))
        lines.append("Listening:   \(paint("http://\(host):\(port)", .bold, .green))")
        lines.append("SQLite WAL:  \(dbPath)")
        if let upstream {
            lines.append("Upstream:    \(upstream.absoluteString)")
        }
        lines.append("")
        lines.append(paint("Drop-in SDK Environment Variables (0 root certs / 0 MITM):", .bold))
        lines.append("  export ANTHROPIC_BASE_URL=http://\(host):\(port)/anthropic")
        lines.append("  export OPENAI_BASE_URL=http://\(host):\(port)/openai/v1")
        lines.append("  export GEMINI_API_BASE_URL=http://\(host):\(port)/gemini")
        lines.append("  export OPENROUTER_BASE_URL=http://\(host):\(port)/openrouter/v1")
        lines.append("")
        lines.append(paint("Streaming live traces (Ctrl+C to stop)...", .dim))
        return lines.joined(separator: "\n")
    }

    func formatLiveTrace(_ trace: TraceRecord) -> String {
        let timeStr = Self.timeFormatter.string(from: trace.timestamp)
        let hitPct = String(format: "%5.1f%%", trace.usage.cacheHitRate * 100.0)
        let ttftStr = trace.ttftMs.map { String(format: "%.0fms", $0) } ?? "-"
        let statusColor: ANSIColor = (200..<300).contains(trace.statusCode) ? .green : .red
        let causeColor: ANSIColor = trace.diff.rootCause.isHealthy ? .green : .yellow
        let badge = trace.diff.rootCause.isHealthy ? "HIT " : "MISS"

        let badgeStyled = paint("[\(badge)]", .bold, trace.diff.rootCause.isHealthy ? .green : .red)
        let causeStyled = paint(trace.diff.rootCause.rawValue, causeColor)
        let statusStyled = paint("\(trace.statusCode)", statusColor)

        var line = "\(paint(timeStr, .dim)) \(badgeStyled) \(statusStyled) \(trace.provider.rawValue)/\(trace.model) "
            + "hit=\(paint(hitPct, .bold)) read=\(trace.usage.cacheReadTokens) write=\(trace.usage.cacheCreationTokens) uncached=\(trace.usage.uncachedInputTokens) "
            + "ttft=\(ttftStr) cost=$\(String(format: "%.4f", trace.cost.actualUSD)) "
            + "saved=$\(String(format: "%.4f", trace.cost.savedUSD)) "

        if trace.cost.wastedUSD > 0 {
            line += paint("wasted=$\(String(format: "%.4f", trace.cost.wastedUSD))", .red, .bold) + " "
        }

        line += causeStyled
        if let path = trace.diff.divergentJsonPath, !trace.diff.rootCause.isHealthy {
            let offsetPart = trace.diff.firstDivergentByteOffset.map { "@byte:\($0)" } ?? ""
            line += " " + paint("(\(path)\(offsetPart))", .cyan)
        }
        return line
    }

    func formatReplayReport(_ report: ShadowReplayReport) -> String {
        var out: [String] = []
        out.append(paint("PrefixLens Shadow Replay Simulation", .bold, .cyan))
        out.append("============================================================")
        out.append(String(format: "Traces Analyzed:           %d", report.traceCount))
        out.append(String(format: "Baseline Cache Hit Rate:   %.1f%%", report.baselineHitRate * 100.0))
        out.append(String(format: "Simulated Cache Hit Rate:  %@", paint(String(format: "%.1f%%", report.simulatedHitRate * 100.0), .bold, .green)))
        out.append(String(format: "Baseline Cost (Replay):    $%.4f  (wasted: $%.4f)", report.baselineTotalCostUSD, report.baselineWastedUSD))
        out.append(String(format: "Simulated Cost (Replay):   $%.4f  (wasted: $%.4f)", report.simulatedTotalCostUSD, report.simulatedWastedUSD))
        out.append(String(format: "Immediate Replay Savings:  %@", paint(String(format: "$%.4f", report.replaySavedUSD), .bold, .green)))
        out.append(String(format: "Projected Monthly Savings: %@ (x%.1f multiplier)", paint(String(format: "$%.2f/mo", report.projectedMonthlySavingsUSD), .bold, .green), report.monthlyMultiplierUsed))
        out.append("")
        out.append(paint("Fixes Simulated:", .bold))
        out.append("  • Dynamic Timestamps Stripped:   \(report.fixedDynamicTimestampCount)")
        out.append("  • Tool Array Orders Stabilized:  \(report.fixedToolOrderDriftCount)")
        out.append("  • Missing Cache Breakpoints:     \(report.fixedMissingBreakpointCount)")
        return out.joined(separator: "\n")
    }

    func formatCIGateReport(_ report: CIGateReport) -> String {
        var out: [String] = []
        let header = report.passed
            ? paint("PASS: PrefixLens CI Cache Gate", .bold, .green)
            : paint("FAIL: PrefixLens CI Cache Gate", .bold, .red)
        out.append(header)
        out.append("------------------------------------------------------------")
        out.append(String(format: "Traces:     %d", report.traceCount))
        out.append(String(format: "Hit Rate:   %.1f%% (min required: %.1f%%)", report.actualHitRate * 100.0, report.minHitRate * 100.0))
        out.append(String(format: "Wasted USD: $%.4f (max allowed: $%.4f)", report.actualWastedUSD, report.maxWastedUSD))
        out.append(String(format: "Total Cost: $%.4f (saved: $%.4f)", report.totalActualUSD, report.totalSavedUSD))

        if !report.failureReasons.isEmpty {
            out.append("")
            out.append(paint("Gate Failure Reasons:", .bold, .red))
            for reason in report.failureReasons {
                out.append("  ✗ \(reason)")
            }
        }

        if !report.violations.isEmpty {
            out.append("")
            out.append(paint("Cache Miss Violations (\(report.violations.count)):", .bold, .yellow))
            for v in report.violations {
                let offsetDesc = v.firstDivergentByteOffset.map { " byte=\($0)" } ?? ""
                out.append("  #\(v.turnIndex) [\(v.provider.rawValue)/\(v.model)] session=\(v.sessionKey)")
                out.append("     Cause:   \(paint(v.rootCause.rawValue, .red)) | Path: \(paint(v.divergentJsonPath, .cyan))\(offsetDesc) | Wasted: $\(String(format: "%.4f", v.wastedUSD))")
                if let before = v.beforeSnippet, let after = v.afterSnippet {
                    out.append("     Before:  \(before)")
                    out.append("     After:   \(after)")
                }
            }
        }
        return out.joined(separator: "\n")
    }

    private static let timeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt
    }()
}
