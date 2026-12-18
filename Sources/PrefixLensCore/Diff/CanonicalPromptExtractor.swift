import Foundation

/// Parses raw HTTP request payloads across Anthropic, OpenAI (Chat & Responses), OpenRouter, and Gemini
/// into deterministic `CanonicalPrompt` structures with exact byte-offset-to-JSONPath mappings.
public enum CanonicalPromptExtractor {

    public static func extract(
        provider: ProviderKind,
        requestPath: String,
        body: Data,
        headers: [String: String] = [:],
        timestamp: Date = Date()
    ) -> CanonicalPrompt? {
        guard !body.isEmpty, let root = try? JSONValue.parse(from: body) else {
            return nil
        }

        let model = resolveModel(provider: provider, requestPath: requestPath, root: root)
        let sessionKey = resolveSessionKey(headers: headers, root: root)

        var segments: [CanonicalSegment] = []
        var breakpoints: [CacheBreakpoint] = []

        switch provider {
        case .anthropic:
            extractAnthropic(root: root, segments: &segments, breakpoints: &breakpoints)
        case .openai, .openrouter, .custom:
            if root["input"] != nil || root["instructions"] != nil {
                extractOpenAIResponses(root: root, segments: &segments, breakpoints: &breakpoints)
            } else if root["contents"] != nil || root["systemInstruction"] != nil || root["system_instruction"] != nil {
                extractGemini(root: root, segments: &segments, breakpoints: &breakpoints)
            } else if root["system"] != nil && root["messages"] != nil {
                // OpenRouter or custom endpoints using Anthropic-compatible schema.
                extractAnthropic(root: root, segments: &segments, breakpoints: &breakpoints)
            } else {
                extractOpenAIChat(root: root, segments: &segments, breakpoints: &breakpoints)
            }
        case .gemini:
            extractGemini(root: root, segments: &segments, breakpoints: &breakpoints)
        }

        var writer = CanonicalByteWriter()
        for segment in segments {
            writer.writeSegment(segment)
        }

        let totalEstimatedTokens = segments.reduce(0) { $0 + $1.estimatedTokens }

        return CanonicalPrompt(
            provider: provider,
            model: model,
            sessionKey: sessionKey,
            timestamp: timestamp,
            segments: segments,
            cacheBreakpoints: breakpoints,
            canonicalBytes: writer.data,
            spans: writer.spans,
            estimatedTokens: totalEstimatedTokens
        )
    }

    // MARK: - Model & Session Resolution

    public static func resolveModel(provider: ProviderKind, requestPath: String, root: JSONValue) -> String {
        if let model = root["model"]?.stringValue, !model.isEmpty {
            return model
        }
        if provider == .gemini || requestPath.contains("/models/") {
            // Match "/models/gemini-2.5-pro:generateContent" -> "gemini-2.5-pro"
            if let modelsRange = requestPath.range(of: "/models/") {
                let tail = requestPath[modelsRange.upperBound...]
                let stopIdx = tail.firstIndex(where: { $0 == ":" || $0 == "/" || $0 == "?" }) ?? tail.endIndex
                let extracted = String(tail[..<stopIdx])
                if !extracted.isEmpty {
                    return extracted
                }
            }
        }
        return "unknown"
    }

    public static func resolveSessionKey(headers: [String: String], root: JSONValue) -> String {
        let lowerHeaders = Dictionary(
            headers.map { ($0.key.lowercased(), $0.value) },
            uniquingKeysWith: { _, last in last }
        )
        for key in ["x-prefixlens-session", "x-session-id", "x-conversation-id"] {
            if let value = lowerHeaders[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        if let userId = root["metadata"]?["user_id"]?.stringValue, !userId.isEmpty {
            return userId
        }
        if let cacheKey = root["prompt_cache_key"]?.stringValue, !cacheKey.isEmpty {
            return cacheKey
        }
        if let user = root["user"]?.stringValue, !user.isEmpty {
            return user
        }
        return "default"
    }

    // MARK: - Provider Extractors

    private static func extractAnthropic(
        root: JSONValue,
        segments: inout [CanonicalSegment],
        breakpoints: inout [CacheBreakpoint]
    ) {
        if let system = root["system"] {
            switch system {
            case .string(let text):
                segments.append(CanonicalSegment(
                    role: .system,
                    jsonPath: "system",
                    subRole: "system",
                    value: .string(text),
                    hasCacheControl: false,
                    estimatedTokens: estimateTokens(for: .string(text))
                ))
            case .array(let blocks):
                for (idx, block) in blocks.enumerated() {
                    let bp = parseCacheControl(in: block, path: "system[\(idx)].cache_control")
                    if let bp { breakpoints.append(bp) }
                    segments.append(CanonicalSegment(
                        role: .system,
                        jsonPath: "system[\(idx)]",
                        subRole: "system",
                        value: block,
                        hasCacheControl: bp != nil,
                        cacheTTL: bp?.ttl,
                        estimatedTokens: estimateTokens(for: block)
                    ))
                }
            default:
                segments.append(CanonicalSegment(
                    role: .system,
                    jsonPath: "system",
                    subRole: "system",
                    value: system,
                    estimatedTokens: estimateTokens(for: system)
                ))
            }
        }

        if let tools = root["tools"]?.arrayValue {
            for (idx, tool) in tools.enumerated() {
                let bp = parseCacheControl(in: tool, path: "tools[\(idx)].cache_control")
                if let bp { breakpoints.append(bp) }
                segments.append(CanonicalSegment(
                    role: .tools,
                    jsonPath: "tools[\(idx)]",
                    subRole: tool["name"]?.stringValue,
                    value: tool,
                    hasCacheControl: bp != nil,
                    cacheTTL: bp?.ttl,
                    estimatedTokens: estimateTokens(for: tool)
                ))
            }
        }

        if let messages = root["messages"]?.arrayValue {
            for (idx, message) in messages.enumerated() {
                let roleStr = message["role"]?.stringValue ?? "user"
                let bp = findMessageCacheBreakpoint(message: message, basePath: "messages[\(idx)]")
                if let bp { breakpoints.append(bp) }
                segments.append(CanonicalSegment(
                    role: .message,
                    jsonPath: "messages[\(idx)]",
                    subRole: roleStr,
                    value: message,
                    hasCacheControl: bp != nil,
                    cacheTTL: bp?.ttl,
                    estimatedTokens: estimateTokens(for: message)
                ))
            }
        }
    }

    private static func extractOpenAIChat(
        root: JSONValue,
        segments: inout [CanonicalSegment],
        breakpoints: inout [CacheBreakpoint]
    ) {
        // Check messages for leading system/developer roles while keeping exact `messages[i]` paths.
        var systemSegments: [CanonicalSegment] = []
        var messageSegments: [CanonicalSegment] = []

        if let messages = root["messages"]?.arrayValue {
            for (idx, message) in messages.enumerated() {
                let roleStr = message["role"]?.stringValue ?? "user"
                let isLeadingSystem = (roleStr == "system" || roleStr == "developer") && messageSegments.isEmpty
                let segRole: SegmentRole = isLeadingSystem ? .system : .message
                let bp = findMessageCacheBreakpoint(message: message, basePath: "messages[\(idx)]")
                if let bp { breakpoints.append(bp) }
                let segment = CanonicalSegment(
                    role: segRole,
                    jsonPath: "messages[\(idx)]",
                    subRole: roleStr,
                    value: message,
                    hasCacheControl: bp != nil,
                    cacheTTL: bp?.ttl,
                    estimatedTokens: estimateTokens(for: message)
                )
                if isLeadingSystem {
                    systemSegments.append(segment)
                } else {
                    messageSegments.append(segment)
                }
            }
        }

        segments.append(contentsOf: systemSegments)

        if let tools = root["tools"]?.arrayValue {
            for (idx, tool) in tools.enumerated() {
                let toolName = tool["function"]?["name"]?.stringValue ?? tool["name"]?.stringValue
                let bp = parseCacheControl(in: tool, path: "tools[\(idx)].cache_control")
                if let bp { breakpoints.append(bp) }
                segments.append(CanonicalSegment(
                    role: .tools,
                    jsonPath: "tools[\(idx)]",
                    subRole: toolName,
                    value: tool,
                    hasCacheControl: bp != nil,
                    cacheTTL: bp?.ttl,
                    estimatedTokens: estimateTokens(for: tool)
                ))
            }
        }

        segments.append(contentsOf: messageSegments)
    }

    private static func extractOpenAIResponses(
        root: JSONValue,
        segments: inout [CanonicalSegment],
        breakpoints: inout [CacheBreakpoint]
    ) {
        if let instructions = root["instructions"] {
            segments.append(CanonicalSegment(
                role: .system,
                jsonPath: "instructions",
                subRole: "system",
                value: instructions,
                estimatedTokens: estimateTokens(for: instructions)
            ))
        }

        if let tools = root["tools"]?.arrayValue {
            for (idx, tool) in tools.enumerated() {
                segments.append(CanonicalSegment(
                    role: .tools,
                    jsonPath: "tools[\(idx)]",
                    subRole: tool["name"]?.stringValue ?? tool["function"]?["name"]?.stringValue,
                    value: tool,
                    estimatedTokens: estimateTokens(for: tool)
                ))
            }
        }

        if let input = root["input"] {
            switch input {
            case .array(let items):
                for (idx, item) in items.enumerated() {
                    let roleStr = item["role"]?.stringValue ?? "user"
                    let isLeadingSystem = (roleStr == "system" || roleStr == "developer") && idx == 0
                    segments.append(CanonicalSegment(
                        role: isLeadingSystem ? .system : .message,
                        jsonPath: "input[\(idx)]",
                        subRole: roleStr,
                        value: item,
                        estimatedTokens: estimateTokens(for: item)
                    ))
                }
            default:
                segments.append(CanonicalSegment(
                    role: .message,
                    jsonPath: "input",
                    subRole: "user",
                    value: input,
                    estimatedTokens: estimateTokens(for: input)
                ))
            }
        }
    }

    private static func extractGemini(
        root: JSONValue,
        segments: inout [CanonicalSegment],
        breakpoints: inout [CacheBreakpoint]
    ) {
        let sysKey = root["systemInstruction"] != nil ? "systemInstruction" : "system_instruction"
        if let sysInst = root[sysKey] {
            if let parts = sysInst["parts"]?.arrayValue {
                for (idx, part) in parts.enumerated() {
                    segments.append(CanonicalSegment(
                        role: .system,
                        jsonPath: "\(sysKey).parts[\(idx)]",
                        subRole: "system",
                        value: part,
                        estimatedTokens: estimateTokens(for: part)
                    ))
                }
            } else {
                segments.append(CanonicalSegment(
                    role: .system,
                    jsonPath: sysKey,
                    subRole: "system",
                    value: sysInst,
                    estimatedTokens: estimateTokens(for: sysInst)
                ))
            }
        }

        if let tools = root["tools"]?.arrayValue {
            for (idx, tool) in tools.enumerated() {
                // Gemini often puts functionDeclarations array inside tools[0]
                if let decls = tool["functionDeclarations"]?.arrayValue {
                    for (dIdx, decl) in decls.enumerated() {
                        segments.append(CanonicalSegment(
                            role: .tools,
                            jsonPath: "tools[\(idx)].functionDeclarations[\(dIdx)]",
                            subRole: decl["name"]?.stringValue,
                            value: decl,
                            estimatedTokens: estimateTokens(for: decl)
                        ))
                    }
                } else {
                    segments.append(CanonicalSegment(
                        role: .tools,
                        jsonPath: "tools[\(idx)]",
                        subRole: tool["name"]?.stringValue,
                        value: tool,
                        estimatedTokens: estimateTokens(for: tool)
                    ))
                }
            }
        }

        let cachedContent = root["cachedContent"]?.stringValue
        if let cachedContent, !cachedContent.isEmpty {
            breakpoints.append(CacheBreakpoint(path: "cachedContent", type: "explicit_cache", ttl: nil))
        }

        if let contents = root["contents"]?.arrayValue {
            for (idx, content) in contents.enumerated() {
                let roleStr = content["role"]?.stringValue ?? "user"
                segments.append(CanonicalSegment(
                    role: .message,
                    jsonPath: "contents[\(idx)]",
                    subRole: roleStr,
                    value: content,
                    hasCacheControl: cachedContent != nil,
                    estimatedTokens: estimateTokens(for: content)
                ))
            }
        }
    }

    // MARK: - Helpers

    private static func parseCacheControl(in obj: JSONValue, path: String) -> CacheBreakpoint? {
        guard let cc = obj["cache_control"] else { return nil }
        let type = cc["type"]?.stringValue ?? "ephemeral"
        let ttl = cc["ttl"]?.stringValue
        return CacheBreakpoint(path: path, type: type, ttl: ttl)
    }

    private static func findMessageCacheBreakpoint(message: JSONValue, basePath: String) -> CacheBreakpoint? {
        if let direct = parseCacheControl(in: message, path: "\(basePath).cache_control") {
            return direct
        }
        if let blocks = message["content"]?.arrayValue {
            for (idx, block) in blocks.enumerated() {
                if let bp = parseCacheControl(in: block, path: "\(basePath).content[\(idx)].cache_control") {
                    return bp
                }
            }
        }
        return nil
    }

    public static func estimateTokens(for value: JSONValue) -> Int {
        let byteCount = value.estimatedUTF8ByteCount
        guard byteCount > 0 else { return 0 }
        return max(1, (byteCount + 3) / 4)
    }

    /// Rebuilds canonical bytes and spans for an edited list of segments (used by Shadow Replay).
    public static func rebuildPrompt(
        from original: CanonicalPrompt,
        segments: [CanonicalSegment],
        breakpoints: [CacheBreakpoint]
    ) -> CanonicalPrompt {
        var writer = CanonicalByteWriter()
        for segment in segments {
            writer.writeSegment(segment)
        }
        let estimated = segments.reduce(0) { $0 + $1.estimatedTokens }
        return CanonicalPrompt(
            provider: original.provider,
            model: original.model,
            sessionKey: original.sessionKey,
            timestamp: original.timestamp,
            segments: segments,
            cacheBreakpoints: breakpoints,
            canonicalBytes: writer.data,
            spans: writer.spans,
            estimatedTokens: estimated
        )
    }
}

/// Writes deterministic UTF-8 canonical byte sequences and maintains leaf-accurate `BytePathSpan` mappings.
public struct CanonicalByteWriter {
    public private(set) var data = Data()
    public private(set) var spans: [BytePathSpan] = []

    /// Semantic priority ordering ensures `name` / `role` / `text` / `content` appear before auxiliary metadata.
    private static let keyPriority: [String: Int] = [
        "name": 0,
        "role": 1,
        "type": 2,
        "text": 3,
        "content": 4,
        "function": 5,
        "description": 6,
        "input_schema": 7,
        "parameters": 8
    ]

    public init() {}

    public mutating func writeSegment(_ segment: CanonicalSegment) {
        let segStart = data.count
        appendUTF8("[\(segment.role.rawValue)]")
        writeValue(segment.value, path: segment.jsonPath, role: segment.role)
        appendUTF8("\n")
        let segEnd = data.count
        spans.append(BytePathSpan(startOffset: segStart, endOffset: segEnd, jsonPath: segment.jsonPath, role: segment.role))
    }

    private mutating func writeValue(_ value: JSONValue, path: String, role: SegmentRole) {
        let start = data.count
        switch value {
        case .string(let str):
            appendUTF8(str)
        case .integer(let intVal):
            appendUTF8(String(intVal))
        case .number(let doubleVal):
            appendUTF8(String(doubleVal))
        case .bool(let boolVal):
            appendUTF8(boolVal ? "true" : "false")
        case .null:
            appendUTF8("null")
        case .array(let elements):
            for (idx, element) in elements.enumerated() {
                if idx > 0 { appendUTF8("\n") }
                writeValue(element, path: "\(path)[\(idx)]", role: role)
            }
        case .object(let pairs):
            let filtered = pairs
                .filter { $0.0 != "cache_control" }
                .sorted { lhs, rhs in
                    let p0 = Self.keyPriority[lhs.0] ?? 100
                    let p1 = Self.keyPriority[rhs.0] ?? 100
                    if p0 != p1 { return p0 < p1 }
                    return lhs.0 < rhs.0
                }
            for (idx, pair) in filtered.enumerated() {
                if idx > 0 { appendUTF8("|") }
                appendUTF8("\(pair.0)=")
                writeValue(pair.1, path: "\(path).\(pair.0)", role: role)
            }
        }
        let end = data.count
        if end > start {
            spans.append(BytePathSpan(startOffset: start, endOffset: end, jsonPath: path, role: role))
        }
    }

    private mutating func appendUTF8(_ string: String) {
        data.append(contentsOf: string.utf8)
    }
}
