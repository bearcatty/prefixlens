import Foundation

/// Compares consecutive prompts in a session down to the exact divergent byte offset, leaf JSONPath,
/// context snippets, and classifies all 7 prompt-cache RootCauses.
public enum PrefixDiffEngine {

    private static let dynamicPatterns: [NSRegularExpression] = {
        let patterns = [
            // ISO-8601 date/time (e.g. 2026-12-14T13:43:42Z or 2026-12-14 13:43:42)
            #"\b20\d{2}[-/]\d{2}[-/]\d{2}(?:[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?)?\b"#,
            // Standalone HH:MM:SS timestamps
            #"\b\d{2}:\d{2}:\d{2}(?:\.\d+)?\b"#,
            // UUID v4 / hex identifiers
            #"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"#,
            // Unix timestamps (10 or 13 digits)
            #"\b1[6-9]\d{8}(?:\d{3})?\b"#,
            // Request / trace / nonce key-value fragments
            #"(?i)(?:request_id|trace_id|nonce|session_nonce|timestamp|current_time)\s*[:=]\s*[A-Za-z0-9_.:-]{4,}"#
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    /// Diagnoses prompt cache behavior comparing `current` against an optional `previous` turn in the same session.
    public static func diagnose(
        previous: CanonicalPrompt?,
        current: CanonicalPrompt,
        usage: TokenUsage? = nil
    ) -> PrefixDiffResult {
        // Case 1: First turn in session (no prior baseline).
        guard let prev = previous else {
            return diagnoseInitialTurn(current: current, usage: usage)
        }

        // Case 2: Model or provider switched within the same session.
        if prev.model != current.model || prev.provider != current.provider {
            let expected = max(prev.estimatedTokens, usage?.totalPromptTokens ?? prev.estimatedTokens)
            return PrefixDiffResult(
                rootCause: .modelOrSystemSwitch,
                firstDivergentByteOffset: 0,
                divergentJsonPath: "model",
                beforeSnippet: "\(prev.provider.rawValue):\(prev.model)",
                afterSnippet: "\(current.provider.rawValue):\(current.model)",
                sharedPrefixBytes: 0,
                previousBytesCount: prev.canonicalBytes.count,
                currentBytesCount: current.canonicalBytes.count,
                expectedCacheableTokens: expected,
                fixSuggestion: RootCause.modelOrSystemSwitch.remediationSuggestion(for: current.provider, path: "model")
            )
        }

        // Byte-level LCP scan.
        let prevBytes = prev.canonicalBytes
        let currBytes = current.canonicalBytes
        let shared = longestCommonPrefixLength(prevBytes, currBytes)
        let isPureAppend = shared == prevBytes.count && currBytes.count >= prevBytes.count

        // Check for mid-history truncation (current lost earlier prefix segments even though bytes matched prefix).
        let isTruncated = shared == currBytes.count && currBytes.count < prevBytes.count

        if !isPureAppend || isTruncated {
            let offset = shared
            let spanInfo = (isTruncated ? prev.jsonPath(at: offset) : current.jsonPath(at: offset))
                ?? prev.jsonPath(at: offset)
            let path = spanInfo?.path ?? "prompt"
            let role = spanInfo?.role ?? .message

            let beforeSnippet = extractUTF8Snippet(from: prevBytes, around: offset)
            let afterSnippet = extractUTF8Snippet(from: currBytes, around: offset)

            let cause = classifyDivergence(
                role: role,
                path: path,
                previous: prev,
                current: current,
                beforeSnippet: beforeSnippet,
                afterSnippet: afterSnippet
            )

            let expectedTokens = max(1, min(prev.estimatedTokens, (prevBytes.count + 3) / 4))
            return PrefixDiffResult(
                rootCause: cause,
                firstDivergentByteOffset: offset,
                divergentJsonPath: path,
                beforeSnippet: beforeSnippet,
                afterSnippet: afterSnippet,
                sharedPrefixBytes: shared,
                previousBytesCount: prevBytes.count,
                currentBytesCount: currBytes.count,
                expectedCacheableTokens: expectedTokens,
                fixSuggestion: cause.remediationSuggestion(for: current.provider, path: path)
            )
        }

        // Prefix matched 100% (identical or pure append). Now evaluate TTL, Breakpoints, and Usage.
        let effectiveTTL = prev.usesOneHourCacheTTL ? 3600.0 : current.provider.defaultCacheTTLSeconds
        let elapsed = current.timestamp.timeIntervalSince(prev.timestamp)
        let totalPrompt = max(current.estimatedTokens, usage?.totalPromptTokens ?? 0)
        let prevTokens = max(prev.estimatedTokens, min(totalPrompt, (prevBytes.count + 3) / 4))

        if let usage {
            if usage.cacheReadTokens > 0 {
                return PrefixDiffResult(
                    rootCause: .cacheHit,
                    sharedPrefixBytes: shared,
                    previousBytesCount: prevBytes.count,
                    currentBytesCount: currBytes.count,
                    expectedCacheableTokens: prevTokens,
                    fixSuggestion: RootCause.cacheHit.remediationSuggestion(for: current.provider, path: nil)
                )
            }

            if elapsed > effectiveTTL {
                return PrefixDiffResult(
                    rootCause: .ttlExpired,
                    divergentJsonPath: "cache_control.ttl",
                    beforeSnippet: "elapsed=\(Int(elapsed))s (limit=\(Int(effectiveTTL))s)",
                    afterSnippet: "cache_read_tokens=0",
                    sharedPrefixBytes: shared,
                    previousBytesCount: prevBytes.count,
                    currentBytesCount: currBytes.count,
                    expectedCacheableTokens: prevTokens,
                    fixSuggestion: RootCause.ttlExpired.remediationSuggestion(for: current.provider, path: nil)
                )
            }

            if totalPrompt > current.provider.minimumCacheableTokens && isMissingBreakpoint(current: current, usage: usage) {
                return PrefixDiffResult(
                    rootCause: .missingCacheBreakpoint,
                    divergentJsonPath: suggestedBreakpointPath(for: current),
                    sharedPrefixBytes: shared,
                    previousBytesCount: prevBytes.count,
                    currentBytesCount: currBytes.count,
                    expectedCacheableTokens: prevTokens,
                    fixSuggestion: RootCause.missingCacheBreakpoint.remediationSuggestion(for: current.provider, path: nil)
                )
            }

            return PrefixDiffResult(
                rootCause: .cacheHit,
                sharedPrefixBytes: shared,
                previousBytesCount: prevBytes.count,
                currentBytesCount: currBytes.count,
                expectedCacheableTokens: prevTokens,
                fixSuggestion: RootCause.cacheHit.remediationSuggestion(for: current.provider, path: nil)
            )
        } else {
            // Offline structural diagnosis (without live API usage tokens).
            if elapsed > effectiveTTL {
                return PrefixDiffResult(
                    rootCause: .ttlExpired,
                    divergentJsonPath: "cache_control.ttl",
                    beforeSnippet: "elapsed=\(Int(elapsed))s (limit=\(Int(effectiveTTL))s)",
                    afterSnippet: "TTL expired",
                    sharedPrefixBytes: shared,
                    previousBytesCount: prevBytes.count,
                    currentBytesCount: currBytes.count,
                    expectedCacheableTokens: prevTokens,
                    fixSuggestion: RootCause.ttlExpired.remediationSuggestion(for: current.provider, path: nil)
                )
            }

            if current.provider == .anthropic,
               current.cacheBreakpoints.isEmpty,
               current.estimatedTokens > current.provider.minimumCacheableTokens
            {
                return PrefixDiffResult(
                    rootCause: .missingCacheBreakpoint,
                    divergentJsonPath: suggestedBreakpointPath(for: current),
                    sharedPrefixBytes: shared,
                    previousBytesCount: prevBytes.count,
                    currentBytesCount: currBytes.count,
                    expectedCacheableTokens: prevTokens,
                    fixSuggestion: RootCause.missingCacheBreakpoint.remediationSuggestion(for: current.provider, path: nil)
                )
            }

            return PrefixDiffResult(
                rootCause: .cacheHit,
                sharedPrefixBytes: shared,
                previousBytesCount: prevBytes.count,
                currentBytesCount: currBytes.count,
                expectedCacheableTokens: prevTokens,
                fixSuggestion: RootCause.cacheHit.remediationSuggestion(for: current.provider, path: nil)
            )
        }
    }

    // MARK: - Internal Helpers

    private static func diagnoseInitialTurn(current: CanonicalPrompt, usage: TokenUsage?) -> PrefixDiffResult {
        let totalTokens = max(current.estimatedTokens, usage?.totalPromptTokens ?? 0)
        if current.provider == .anthropic,
           current.cacheBreakpoints.isEmpty,
           totalTokens > current.provider.minimumCacheableTokens,
           (usage?.cacheCreationTokens ?? 0) == 0,
           (usage?.cacheReadTokens ?? 0) == 0
        {
            let staticTokens = current.systemSegments.reduce(0) { $0 + $1.estimatedTokens }
                + current.toolSegments.reduce(0) { $0 + $1.estimatedTokens }
            let expected = max(staticTokens, totalTokens)
            return PrefixDiffResult(
                rootCause: .missingCacheBreakpoint,
                divergentJsonPath: suggestedBreakpointPath(for: current),
                sharedPrefixBytes: 0,
                previousBytesCount: 0,
                currentBytesCount: current.canonicalBytes.count,
                expectedCacheableTokens: expected,
                fixSuggestion: RootCause.missingCacheBreakpoint.remediationSuggestion(for: current.provider, path: nil)
            )
        }

        return PrefixDiffResult(
            rootCause: .cacheHit,
            sharedPrefixBytes: 0,
            previousBytesCount: 0,
            currentBytesCount: current.canonicalBytes.count,
            expectedCacheableTokens: 0,
            fixSuggestion: RootCause.cacheHit.remediationSuggestion(for: current.provider, path: nil)
        )
    }

    private static func classifyDivergence(
        role: SegmentRole,
        path: String,
        previous: CanonicalPrompt,
        current: CanonicalPrompt,
        beforeSnippet: String,
        afterSnippet: String
    ) -> RootCause {
        switch role {
        case .tools:
            return .toolOrderDrift
        case .message:
            return .midHistoryMutation
        case .system:
            // Distinguish localized dynamic timestamp/UUID injection from a wholesale system prompt replacement.
            let prevSys = previous.systemSegments.map { $0.value.plainTextSummary }.joined(separator: "\n")
            let currSys = current.systemSegments.map { $0.value.plainTextSummary }.joined(separator: "\n")
            let overlap = stringSimilarityRatio(prevSys, currSys)
            let looksDynamic = matchesDynamicPattern(beforeSnippet) || matchesDynamicPattern(afterSnippet)
                || matchesDynamicPatternInDifference(prevSys, currSys)

            if looksDynamic || overlap >= 0.45 {
                return .dynamicTimestampInSystem
            }
            return .modelOrSystemSwitch
        }
    }

    private static func isMissingBreakpoint(current: CanonicalPrompt, usage: TokenUsage) -> Bool {
        if current.provider == .anthropic {
            return current.cacheBreakpoints.isEmpty && usage.cacheCreationTokens == 0 && usage.cacheReadTokens == 0
        }
        return usage.cacheReadTokens == 0 && usage.cacheCreationTokens == 0 && current.cacheBreakpoints.isEmpty
    }

    private static func suggestedBreakpointPath(for prompt: CanonicalPrompt) -> String {
        if let lastTool = prompt.toolSegments.last {
            return "\(lastTool.jsonPath).cache_control"
        }
        if let lastSys = prompt.systemSegments.last {
            return "\(lastSys.jsonPath).cache_control"
        }
        if let lastMsg = prompt.messageSegments.last {
            return "\(lastMsg.jsonPath).cache_control"
        }
        return "system[0].cache_control"
    }

    public static func longestCommonPrefixLength(_ lhs: Data, _ rhs: Data) -> Int {
        let limit = min(lhs.count, rhs.count)
        guard limit > 0 else { return 0 }
        return lhs.withUnsafeBytes { lhsRaw in
            rhs.withUnsafeBytes { rhsRaw in
                let p1 = lhsRaw.bindMemory(to: UInt8.self)
                let p2 = rhsRaw.bindMemory(to: UInt8.self)
                var i = 0
                // Fast word-at-a-time scan before tail byte scan.
                while i + 8 <= limit {
                    let w1 = lhsRaw.loadUnaligned(fromByteOffset: i, as: UInt64.self)
                    let w2 = rhsRaw.loadUnaligned(fromByteOffset: i, as: UInt64.self)
                    if w1 != w2 { break }
                    i += 8
                }
                while i < limit && p1[i] == p2[i] {
                    i += 1
                }
                return i
            }
        }
    }

    /// Extracts a valid UTF-8 window centered around `offset`, stripping non-printable control chars cleanly.
    public static func extractUTF8Snippet(from data: Data, around offset: Int, radius: Int = 48) -> String {
        guard !data.isEmpty else { return "" }
        let clampedOffset = max(0, min(offset, data.count))
        var start = max(0, clampedOffset - radius)
        var end = min(data.count, clampedOffset + radius)

        // Advance `start` past UTF-8 continuation bytes (10xxxxxx) so we never cut mid-codepoint.
        while start < end && (data[start] & 0b1100_0000) == 0b1000_0000 {
            start += 1
        }
        // Trim `end` back if it lands in the middle of a multi-byte UTF-8 sequence.
        while end > start && end < data.count && (data[end] & 0b1100_0000) == 0b1000_0000 {
            end -= 1
        }

        let slice = data.subdata(in: start..<end)
        let raw = String(decoding: slice, as: UTF8.self)
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "")
        let prefixDots = start > 0 ? "..." : ""
        let suffixDots = end < data.count ? "..." : ""
        return "\(prefixDots)\(raw)\(suffixDots)"
    }

    public static func matchesDynamicPattern(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return dynamicPatterns.contains { $0.firstMatch(in: text, options: [], range: range) != nil }
    }

    private static func matchesDynamicPatternInDifference(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        var prefix = 0
        let minLen = min(a.count, b.count)
        while prefix < minLen && a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < (minLen - prefix) && a[a.count - 1 - suffix] == b[b.count - 1 - suffix] {
            suffix += 1
        }
        // Clamp regex scan window to 4 KB around divergence so multi-MB prompt diffs stay O(1) for regex.
        let maxRegexWindow = 4096
        let leftStart = max(0, prefix - 16)
        let leftEnd = min(a.count, min(a.count - suffix + 16, leftStart + maxRegexWindow))
        let rightStart = max(0, prefix - 16)
        let rightEnd = min(b.count, min(b.count - suffix + 16, rightStart + maxRegexWindow))
        let leftDiff = extractSlice(bytes: a, from: leftStart, to: leftEnd)
        let rightDiff = extractSlice(bytes: b, from: rightStart, to: rightEnd)
        return matchesDynamicPattern(leftDiff) || matchesDynamicPattern(rightDiff)
    }

    private static func extractSlice(bytes: [UInt8], from: Int, to: Int) -> String {
        guard from < to else { return "" }
        return String(decoding: bytes[from..<to], as: UTF8.self)
    }

    /// Computes prefix+suffix similarity ratio in `[0.0, 1.0]` in O(N) time.
    public static func stringSimilarityRatio(_ lhs: String, _ rhs: String) -> Double {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        let maxLen = max(a.count, b.count)
        guard maxLen > 0 else { return 1.0 }
        let minLen = min(a.count, b.count)

        var prefix = 0
        while prefix < minLen && a[prefix] == b[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < (minLen - prefix) && a[a.count - 1 - suffix] == b[b.count - 1 - suffix] {
            suffix += 1
        }
        return Double(prefix + suffix) / Double(maxLen)
    }
}
