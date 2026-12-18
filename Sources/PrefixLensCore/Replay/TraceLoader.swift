import Foundation

public enum TraceLoadError: Error, LocalizedError, Sendable {
    case fileNotFound(String)
    case unsupportedFormat(String)
    case malformedJSONL(line: Int, reason: String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let path): return "Trace input file not found: \(path)"
        case .unsupportedFormat(let msg): return "Unsupported trace format: \(msg)"
        case .malformedJSONL(let line, let reason): return "Malformed JSONL at line \(line): \(reason)"
        }
    }
}

/// Loads `TraceRecord` histories from SQLite WAL databases, `.prefixlens.json` bundles, or `.jsonl` cassette files.
public enum TraceLoader {

    public static func load(from url: URL) async throws -> [TraceRecord] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw TraceLoadError.fileNotFound(url.path)
        }

        if isSQLiteFile(url) {
            let store = try TraceStore(databaseURL: url)
            return try await store.fetchTraces(ascending: true)
        }

        let ext = url.pathExtension.lowercased()
        if ext == "json" {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let bundle = try? decoder.decode(DiagnosticBundle.self, from: data) {
                return bundle.traces
            }
            if let array = try? decoder.decode([TraceRecord].self, from: data) {
                return array
            }
            throw TraceLoadError.unsupportedFormat("JSON file is neither a DiagnosticBundle nor [TraceRecord].")
        }

        // Default: parse line-delimited JSONL (supporting both TraceRecord lines and raw cassette lines).
        return try loadJSONL(from: url)
    }

    private static func isSQLiteFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "sqlite" || ext == "sqlite3" || ext == "db" {
            return true
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let magic = handle.readData(ofLength: 16)
        return magic.starts(with: Data("SQLite format 3\0".utf8))
    }

    private static func loadJSONL(from url: URL) throws -> [TraceRecord] {
        let content = try String(contentsOf: url, encoding: .utf8)
        let lines = content.components(separatedBy: .newlines)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var traces: [TraceRecord] = []
        var latestByExactKey: [String: CanonicalPrompt] = [:]
        var latestBySessionKey: [String: CanonicalPrompt] = [:]
        var syntheticBaseTime = Date(timeIntervalSince1970: 1_765_700_000)

        for (index, rawLine) in lines.enumerated() {
            let lineNum = index + 1
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            guard let lineData = trimmed.data(using: .utf8) else {
                throw TraceLoadError.malformedJSONL(line: lineNum, reason: "Invalid UTF-8")
            }

            if let record = try? decoder.decode(TraceRecord.self, from: lineData) {
                traces.append(record)
                if let prompt = record.canonicalPrompt {
                    latestByExactKey["\(record.provider.rawValue)|\(prompt.model)|\(prompt.sessionKey)"] = prompt
                    latestBySessionKey["\(record.provider.rawValue)|\(prompt.sessionKey)"] = prompt
                }
                continue
            }

            guard let json = try? JSONValue.parse(from: lineData) else {
                throw TraceLoadError.malformedJSONL(line: lineNum, reason: "Invalid JSON object")
            }

            let record = try buildTraceFromCassette(
                json: json,
                lineNum: lineNum,
                fallbackTimestamp: syntheticBaseTime,
                latestByExactKey: &latestByExactKey,
                latestBySessionKey: &latestBySessionKey
            )
            traces.append(record)
            syntheticBaseTime = syntheticBaseTime.addingTimeInterval(2.0)
        }

        return traces
    }

    private static func buildTraceFromCassette(
        json: JSONValue,
        lineNum: Int,
        fallbackTimestamp: Date,
        latestByExactKey: inout [String: CanonicalPrompt],
        latestBySessionKey: inout [String: CanonicalPrompt]
    ) throws -> TraceRecord {
        let providerStr = json["provider"]?.stringValue?.lowercased() ?? inferProviderFromCassette(json)
        let provider = ProviderKind(rawValue: providerStr) ?? .custom

        let timestamp: Date
        if let tsDouble = numericDouble(json["timestamp"]) {
            timestamp = Date(timeIntervalSince1970: tsDouble)
        } else if let tsString = json["timestamp"]?.stringValue,
                  let parsed = parseISO8601(tsString)
        {
            timestamp = parsed
        } else {
            timestamp = fallbackTimestamp
        }

        let requestObj = json["request"] ?? json
        let requestPath = json["requestPath"]?.stringValue
            ?? json["path"]?.stringValue
            ?? defaultPath(for: provider)

        var headerDict: [String: String] = [:]
        if let session = json["sessionKey"]?.stringValue ?? json["session_id"]?.stringValue {
            headerDict["x-prefixlens-session"] = session
        }

        let reqFoundation = requestObj.toFoundation()
        guard JSONSerialization.isValidJSONObject(reqFoundation),
              let reqData = try? JSONSerialization.data(withJSONObject: reqFoundation, options: [])
        else {
            throw TraceLoadError.malformedJSONL(line: lineNum, reason: "Cannot serialize request body")
        }

        guard let prompt = CanonicalPromptExtractor.extract(
            provider: provider,
            requestPath: requestPath,
            body: reqData,
            headers: headerDict,
            timestamp: timestamp
        ) else {
            throw TraceLoadError.malformedJSONL(line: lineNum, reason: "Unable to parse canonical prompt")
        }

        let model = json["model"]?.stringValue ?? prompt.model
        let usage = parseCassetteUsage(json: json, provider: provider, fallbackTokens: prompt.estimatedTokens)

        let exactKey = "\(provider.rawValue)|\(model)|\(prompt.sessionKey)"
        let sessionOnlyKey = "\(provider.rawValue)|\(prompt.sessionKey)"
        let previous: CanonicalPrompt?
        if let exact = latestByExactKey[exactKey] {
            if let latestSession = latestBySessionKey[sessionOnlyKey], latestSession.timestamp > exact.timestamp {
                previous = latestSession
            } else {
                previous = exact
            }
        } else {
            previous = latestBySessionKey[sessionOnlyKey]
        }

        let diff = PrefixDiffEngine.diagnose(previous: previous, current: prompt, usage: usage)
        latestByExactKey[exactKey] = prompt
        latestBySessionKey[sessionOnlyKey] = prompt

        let expectedTokens = diff.expectedCacheableTokens > 0 ? diff.expectedCacheableTokens : prompt.estimatedTokens
        let cost = CostCalculator.calculate(
            usage: usage,
            model: model,
            rootCause: diff.rootCause,
            expectedCacheableTokens: expectedTokens,
            usesOneHourCacheTTL: prompt.usesOneHourCacheTTL
        )

        return TraceRecord(
            timestamp: timestamp,
            provider: provider,
            model: model,
            sessionKey: prompt.sessionKey,
            httpMethod: "POST",
            requestPath: requestPath,
            statusCode: 200,
            isStreaming: true,
            ttftMs: numericDouble(json["ttftMs"]),
            latencyMs: numericDouble(json["latencyMs"]) ?? 420.0,
            usage: usage,
            cost: cost,
            diff: diff,
            canonicalPrompt: prompt
        )
    }

    private static func inferProviderFromCassette(_ json: JSONValue) -> String {
        let req = json["request"] ?? json
        if req["system"] != nil && req["messages"] != nil { return "anthropic" }
        if req["contents"] != nil || req["systemInstruction"] != nil { return "gemini" }
        if req["messages"] != nil || req["input"] != nil { return "openai" }
        if let model = req["model"]?.stringValue?.lowercased() {
            if model.contains("claude") { return "anthropic" }
            if model.contains("gemini") { return "gemini" }
            if model.contains("gpt") || model.hasPrefix("o3") || model.hasPrefix("o4") { return "openai" }
        }
        return "custom"
    }

    private static func defaultPath(for provider: ProviderKind) -> String {
        switch provider {
        case .anthropic: return "/anthropic/v1/messages"
        case .openai: return "/openai/v1/chat/completions"
        case .gemini: return "/gemini/v1beta/models/gemini-2.5-pro:streamGenerateContent"
        case .openrouter: return "/openrouter/v1/chat/completions"
        case .custom: return "/custom/v1/chat/completions"
        }
    }

    private static func parseCassetteUsage(json: JSONValue, provider: ProviderKind, fallbackTokens: Int) -> TokenUsage {
        if let usageObj = json["usage"] ?? json["usageMetadata"] {
            let usageSource: JSONValue
            if json["usageMetadata"] != nil {
                usageSource = .object([("usageMetadata", usageObj)])
            } else {
                usageSource = .object([("usage", usageObj)])
            }
            if let data = try? JSONSerialization.data(withJSONObject: usageSource.toFoundation(), options: []) {
                let extracted = UsageExtractor.extract(from: data, provider: provider, isSSE: false)
                if extracted.usage.totalPromptTokens > 0 || extracted.usage.outputTokens > 0 {
                    return extracted.usage
                }
            }
        }
        return TokenUsage(provider: provider, rawInputTokens: fallbackTokens, cacheCreationTokens: 0, cacheReadTokens: 0, outputTokens: 120)
    }

    private static func numericDouble(_ val: JSONValue?) -> Double? {
        guard let val else { return nil }
        switch val {
        case .integer(let i): return Double(i)
        case .number(let d): return d
        default: return nil
        }
    }

    private static func parseISO8601(_ str: String) -> Date? {
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: str) { return d }
        let f2 = ISO8601DateFormatter()
        return f2.date(from: str)
    }
}
