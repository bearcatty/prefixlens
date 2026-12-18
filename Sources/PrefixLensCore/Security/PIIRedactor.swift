import Foundation

/// Scrubs sensitive credentials and personally identifiable information (PII) before disk storage or diagnostic export.
public enum PIIRedactor {

    /// Header names that MUST NEVER be persisted to disk or diagnostic bundles.
    public static let secretHeaderNames: Set<String> = [
        "authorization",
        "proxy-authorization",
        "x-api-key",
        "x-goog-api-key",
        "api-key",
        "x-openrouter-api-key",
        "cookie",
        "set-cookie",
        "x-auth-token",
        "x-access-token"
    ]

    /// Allowlisted safe metadata headers that may be persisted for diagnostic context.
    public static let safeDiagnosticHeaderAllowlist: Set<String> = [
        "anthropic-version",
        "anthropic-beta",
        "content-type",
        "user-agent",
        "openai-beta",
        "openai-organization",
        "x-prefixlens-session",
        "x-session-id",
        "x-conversation-id"
    ]

    private struct RedactionRule {
        let literalHint: String?
        let caseInsensitiveHint: Bool
        let regex: NSRegularExpression
        let replacement: String

        func apply(to text: String) -> String {
            if let hint = literalHint {
                let found = caseInsensitiveHint
                    ? text.range(of: hint, options: .caseInsensitive) != nil
                    : text.contains(hint)
                if !found { return text }
            }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: replacement)
        }
    }

    /// Credential & secret rules enforced unconditionally before BOTH SQLite persistence and `.prefixlens.json` export.
    private static let secretRules: [RedactionRule] = {
        let specs: [(hint: String?, ci: Bool, pattern: String, replacement: String)] = [
            // 1. Anthropic keys (must run before generic `sk-` rule)
            ("sk-ant-", false, #"sk-ant-[A-Za-z0-9_-]{8,}"#, "[REDACTED_ANTHROPIC_KEY]"),
            // 2. OpenRouter keys
            ("sk-or-v1-", false, #"sk-or-v1-[A-Za-z0-9_-]{8,}"#, "[REDACTED_OPENROUTER_KEY]"),
            // 3. OpenAI / generic `sk-` keys
            ("sk-", false, #"sk-(?:proj-|svcacct-|admin-)?[A-Za-z0-9_-]{12,}"#, "[REDACTED_API_KEY]"),
            // 4. Google / Gemini API keys
            ("AIza", false, #"AIza[0-9A-Za-z_-]{20,}"#, "[REDACTED_GOOGLE_KEY]"),
            // 5. JWTs (header.payload.signature)
            ("eyJ", false, #"\beyJ[A-Za-z0-9_-]{6,}\.eyJ[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}\b"#, "[REDACTED_JWT]"),
            // 6. Bearer tokens (capture prefix case-insensitively)
            ("bearer", true, #"(?i)\b(Bearer\s+)[A-Za-z0-9._~+/=-]{8,}"#, "$1[REDACTED_TOKEN]"),
            // 7. Inline API key headers inside prompt text (x-api-key: ..., x-goog-api-key: ..., api-key: ...)
            ("api-key", true, #"(?i)\b((?:x-api-key|x-goog-api-key|x-openrouter-api-key|api-key)\s*[:=]\s*)[A-Za-z0-9._~+/=-]{6,}"#, "$1[REDACTED_API_KEY]"),
            // 8. Query parameter credentials (?key=..., &api_key=..., &token=...)
            ("=", false, #"(?i)([?&](?:key|api_key|token|access_token)=)[^&\s]+"#, "$1[REDACTED]")
        ]
        return specs.compactMap { spec in
            guard let regex = try? NSRegularExpression(pattern: spec.pattern) else { return nil }
            return RedactionRule(literalHint: spec.hint, caseInsensitiveHint: spec.ci, regex: regex, replacement: spec.replacement)
        }
    }()

    /// Additional PII rules applied during external `.prefixlens.json` diagnostic export.
    private static let piiRules: [RedactionRule] = {
        let specs: [(hint: String?, ci: Bool, pattern: String, replacement: String)] = [
            // Email addresses
            ("@", false, #"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#, "[REDACTED_EMAIL]"),
            // Phone numbers (international E.164 / US / CN mobile, carefully avoiding ISO dates & UUIDs)
            (nil, false, #"(?<![0-9A-Fa-f-])(?:\+\d{1,3}[\s.-]?\(?\d{2,4}\)?[\s.-]?\d{3,4}[\s.-]?\d{4}|\(\d{3}\)\s?\d{3}[-.\s]?\d{4}|\b1[3-9]\d{9}\b|\b\d{3}[-.\s]\d{3}[-.\s]\d{4}\b)(?![0-9A-Fa-f-])"#, "[REDACTED_PHONE]")
        ]
        return specs.compactMap { spec in
            guard let regex = try? NSRegularExpression(pattern: spec.pattern) else { return nil }
            return RedactionRule(literalHint: spec.hint, caseInsensitiveHint: spec.ci, regex: regex, replacement: spec.replacement)
        }
    }()

    /// Filters HTTP headers down to non-secret allowlisted diagnostic headers and scrubs any stray secrets.
    public static func sanitizeHeaders(_ headers: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (rawKey, value) in headers {
            let lower = rawKey.lowercased()
            if secretHeaderNames.contains(lower) {
                continue
            }
            if safeDiagnosticHeaderAllowlist.contains(lower) {
                result[lower] = redact(value)
            }
        }
        return result
    }

    /// Strips sensitive query string parameters like `?key=...` from request paths prior to persistence.
    public static func sanitizeRequestPath(_ path: String) -> String {
        guard let qIndex = path.firstIndex(of: "?") else { return path }
        let base = String(path[..<qIndex])
        let query = String(path[path.index(after: qIndex)...])
        let parts = query.split(separator: "&", omittingEmptySubsequences: false).map { part -> String in
            let s = String(part)
            if let eq = s.firstIndex(of: "=") {
                let name = s[..<eq].lowercased()
                if name == "key" || name == "api_key" || name == "token" || name == "access_token" || name == "auth" {
                    return "\(s[..<eq])=[REDACTED]"
                }
            }
            return redact(s)
        }
        return "\(base)?\(parts.joined(separator: "&"))"
    }

    /// Redacts ONLY credentials/secrets (`sk-ant-`, `sk-`, `AIza`, JWTs, `Bearer ...`, `x-api-key: ...`, `?key=...`).
    /// Used unconditionally before writing ANY trace to local SQLite so no API key or token can ever reach disk.
    public static func redactSecretsOnly(_ input: String) -> String {
        guard !input.isEmpty else { return input }
        var current = input
        for rule in secretRules {
            current = rule.apply(to: current)
        }
        return current
    }

    /// Redacts emails, Bearer tokens, API keys (`sk-ant-`, `sk-`, `AIza`), `x-api-key`, JWTs, and phone numbers in arbitrary text.
    public static func redact(_ input: String) -> String {
        guard !input.isEmpty else { return input }
        var current = redactSecretsOnly(input)
        for rule in piiRules {
            current = rule.apply(to: current)
        }
        return current
    }

    /// Recursively redacts ONLY credentials/secrets inside a `JSONValue` for local SQLite storage.
    public static func redactSecretsInJSON(_ value: JSONValue) -> JSONValue {
        switch value {
        case .string(let s):
            return .string(redactSecretsOnly(s))
        case .array(let arr):
            return .array(arr.map(redactSecretsInJSON))
        case .object(let pairs):
            return .object(pairs.map { key, val in
                if secretHeaderNames.contains(key.lowercased()) {
                    return (key, .string("[REDACTED_SECRET]"))
                }
                return (key, redactSecretsInJSON(val))
            })
        default:
            return value
        }
    }

    /// Recursively redacts all string leaves (secrets + PII) inside a `JSONValue`.
    public static func redactJSON(_ value: JSONValue) -> JSONValue {
        switch value {
        case .string(let s):
            return .string(redact(s))
        case .array(let arr):
            return .array(arr.map(redactJSON))
        case .object(let pairs):
            return .object(pairs.compactMap { key, val in
                if secretHeaderNames.contains(key.lowercased()) {
                    return (key, .string("[REDACTED_SECRET]"))
                }
                return (key, redactJSON(val))
            })
        default:
            return value
        }
    }

    /// Redacts credentials/secrets inside a `CanonicalPrompt` prior to local SQLite persistence,
    /// avoiding unnecessary rebuilds when no secret was modified.
    public static func redactSecretsInPrompt(_ prompt: CanonicalPrompt) -> CanonicalPrompt {
        var didModify = false
        let scrubbedSession = redactSecretsOnly(prompt.sessionKey)
        if scrubbedSession != prompt.sessionKey {
            didModify = true
        }
        let scrubbedSegments: [CanonicalSegment] = prompt.segments.map { seg in
            let scrubbedVal = redactSecretsInJSON(seg.value)
            if scrubbedVal != seg.value {
                didModify = true
            }
            return CanonicalSegment(
                role: seg.role,
                jsonPath: seg.jsonPath,
                subRole: seg.subRole,
                value: scrubbedVal,
                hasCacheControl: seg.hasCacheControl,
                cacheTTL: seg.cacheTTL,
                estimatedTokens: seg.estimatedTokens
            )
        }
        guard didModify else { return prompt }
        return CanonicalPromptExtractor.rebuildPrompt(
            from: CanonicalPrompt(
                provider: prompt.provider,
                model: prompt.model,
                sessionKey: scrubbedSession,
                timestamp: prompt.timestamp,
                segments: scrubbedSegments,
                cacheBreakpoints: prompt.cacheBreakpoints,
                canonicalBytes: Data(),
                spans: [],
                estimatedTokens: prompt.estimatedTokens
            ),
            segments: scrubbedSegments,
            breakpoints: prompt.cacheBreakpoints
        )
    }

    /// Produces a credential-free copy of a `TraceRecord` safe for local SQLite persistence.
    public static func redactSecretsInTrace(_ trace: TraceRecord) -> TraceRecord {
        let scrubbedDiff = PrefixDiffResult(
            rootCause: trace.diff.rootCause,
            firstDivergentByteOffset: trace.diff.firstDivergentByteOffset,
            divergentJsonPath: trace.diff.divergentJsonPath,
            beforeSnippet: trace.diff.beforeSnippet.map(redactSecretsOnly),
            afterSnippet: trace.diff.afterSnippet.map(redactSecretsOnly),
            sharedPrefixBytes: trace.diff.sharedPrefixBytes,
            previousBytesCount: trace.diff.previousBytesCount,
            currentBytesCount: trace.diff.currentBytesCount,
            expectedCacheableTokens: trace.diff.expectedCacheableTokens,
            fixSuggestion: redactSecretsOnly(trace.diff.fixSuggestion)
        )
        return TraceRecord(
            id: trace.id,
            timestamp: trace.timestamp,
            provider: trace.provider,
            model: trace.model,
            sessionKey: redactSecretsOnly(trace.sessionKey),
            httpMethod: trace.httpMethod,
            requestPath: sanitizeRequestPath(trace.requestPath),
            statusCode: trace.statusCode,
            isStreaming: trace.isStreaming,
            ttftMs: trace.ttftMs,
            latencyMs: trace.latencyMs,
            usage: trace.usage,
            cost: trace.cost,
            diff: scrubbedDiff,
            canonicalPrompt: trace.canonicalPrompt.map(redactSecretsInPrompt),
            sanitizedHeaders: sanitizeHeaders(trace.sanitizedHeaders)
        )
    }

    /// Redacts a `CanonicalPrompt` for external diagnostic sharing.
    public static func redactPrompt(_ prompt: CanonicalPrompt) -> CanonicalPrompt {
        let redactedSegments = prompt.segments.map { seg in
            CanonicalSegment(
                role: seg.role,
                jsonPath: seg.jsonPath,
                subRole: seg.subRole,
                value: redactJSON(seg.value),
                hasCacheControl: seg.hasCacheControl,
                cacheTTL: seg.cacheTTL,
                estimatedTokens: seg.estimatedTokens
            )
        }
        return CanonicalPromptExtractor.rebuildPrompt(
            from: CanonicalPrompt(
                provider: prompt.provider,
                model: prompt.model,
                sessionKey: redact(prompt.sessionKey),
                timestamp: prompt.timestamp,
                segments: redactedSegments,
                cacheBreakpoints: prompt.cacheBreakpoints,
                canonicalBytes: Data(),
                spans: [],
                estimatedTokens: prompt.estimatedTokens
            ),
            segments: redactedSegments,
            breakpoints: prompt.cacheBreakpoints
        )
    }

    /// Produces a PII-redacted copy of a `TraceRecord` safe for `.prefixlens.json` export.
    public static func redactTrace(_ trace: TraceRecord) -> TraceRecord {
        let redactedDiff = PrefixDiffResult(
            rootCause: trace.diff.rootCause,
            firstDivergentByteOffset: trace.diff.firstDivergentByteOffset,
            divergentJsonPath: trace.diff.divergentJsonPath,
            beforeSnippet: trace.diff.beforeSnippet.map(redact),
            afterSnippet: trace.diff.afterSnippet.map(redact),
            sharedPrefixBytes: trace.diff.sharedPrefixBytes,
            previousBytesCount: trace.diff.previousBytesCount,
            currentBytesCount: trace.diff.currentBytesCount,
            expectedCacheableTokens: trace.diff.expectedCacheableTokens,
            fixSuggestion: redact(trace.diff.fixSuggestion)
        )
        return TraceRecord(
            id: trace.id,
            timestamp: trace.timestamp,
            provider: trace.provider,
            model: trace.model,
            sessionKey: redact(trace.sessionKey),
            httpMethod: trace.httpMethod,
            requestPath: sanitizeRequestPath(trace.requestPath),
            statusCode: trace.statusCode,
            isStreaming: trace.isStreaming,
            ttftMs: trace.ttftMs,
            latencyMs: trace.latencyMs,
            usage: trace.usage,
            cost: trace.cost,
            diff: redactedDiff,
            canonicalPrompt: trace.canonicalPrompt.map(redactPrompt),
            sanitizedHeaders: sanitizeHeaders(trace.sanitizedHeaders)
        )
    }

    /// Returns `true` if the text still contains an unredacted credential pattern (used as a runtime defense-in-depth guard before writing exports).
    public static func containsUnredactedSecret(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        for rule in secretRules {
            if let hint = rule.literalHint {
                let found = rule.caseInsensitiveHint
                    ? text.range(of: hint, options: .caseInsensitive) != nil
                    : text.contains(hint)
                if !found { continue }
            }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if rule.regex.firstMatch(in: text, options: [], range: range) != nil {
                // Skip already-redacted placeholders such as `Bearer [REDACTED_TOKEN]` or `x-api-key: [REDACTED_API_KEY]`.
                let scrubbed = rule.apply(to: text)
                if scrubbed != text {
                    return true
                }
            }
        }
        return false
    }

    /// Creates a redacted `DiagnosticBundle` ready for `.prefixlens.json` serialization.
    public static func exportBundle(from traces: [TraceRecord]) -> DiagnosticBundle {
        let redacted = traces.map(redactTrace)
        return DiagnosticBundle(
            schemaVersion: 1,
            exportedAt: Date(),
            summary: TraceSummary(traces: redacted),
            traces: redacted
        )
    }
}
