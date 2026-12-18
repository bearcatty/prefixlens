import Foundation

/// Thread-safe, deterministic JSON AST for exact canonical serialization and path tracking.
public enum JSONValue: Sendable, Equatable, Hashable, Codable {
    case object([(String, JSONValue)])
    case array([JSONValue])
    case string(String)
    case integer(Int64)
    case number(Double)
    case bool(Bool)
    case null

    public static func == (lhs: JSONValue, rhs: JSONValue) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null):
            return true
        case let (.bool(a), .bool(b)):
            return a == b
        case let (.integer(a), .integer(b)):
            return a == b
        case let (.number(a), .number(b)):
            return a == b
        case let (.integer(a), .number(b)):
            return Double(a) == b
        case let (.number(a), .integer(b)):
            return a == Double(b)
        case let (.string(a), .string(b)):
            return a == b
        case let (.array(a), .array(b)):
            return a == b
        case let (.object(a), .object(b)):
            guard a.count == b.count else { return false }
            let sortedA = a.sorted { $0.0 < $1.0 }
            let sortedB = b.sorted { $0.0 < $1.0 }
            return zip(sortedA, sortedB).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        default:
            return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .null:
            hasher.combine(0)
        case .bool(let v):
            hasher.combine(1)
            hasher.combine(v)
        case .integer(let v):
            hasher.combine(2)
            hasher.combine(v)
        case .number(let v):
            hasher.combine(3)
            hasher.combine(v)
        case .string(let v):
            hasher.combine(4)
            hasher.combine(v)
        case .array(let arr):
            hasher.combine(5)
            hasher.combine(arr)
        case .object(let pairs):
            hasher.combine(6)
            for (k, v) in pairs.sorted(by: { $0.0 < $1.0 }) {
                hasher.combine(k)
                hasher.combine(v)
            }
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let intVal = try? container.decode(Int64.self) {
            self = .integer(intVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self = .number(doubleVal)
        } else if let str = try? container.decode(String.self) {
            self = .string(str)
        } else if let arr = try? container.decode([JSONValue].self) {
            self = .array(arr)
        } else if let dict = try? container.decode([String: JSONValue].self) {
            let sorted = dict.keys.sorted().compactMap { key in
                dict[key].map { (key, $0) }
            }
            self = .object(sorted)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let v):
            try container.encode(v)
        case .integer(let v):
            try container.encode(v)
        case .number(let v):
            try container.encode(v)
        case .string(let v):
            try container.encode(v)
        case .array(let arr):
            try container.encode(arr)
        case .object(let pairs):
            var keyed = Dictionary<String, JSONValue>(minimumCapacity: pairs.count)
            for (k, v) in pairs {
                keyed[k] = v
            }
            try container.encode(keyed)
        }
    }

    public static func parse(from data: Data) throws -> JSONValue {
        let obj = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        return fromFoundation(obj)
    }

    public static func fromFoundation(_ any: Any) -> JSONValue {
        if any is NSNull {
            return .null
        }
        if let num = any as? NSNumber {
            // CFBoolean bridges as NSNumber; detect true ObjC boolean vs 0/1 numeric.
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            let doubleVal = num.doubleValue
            if floor(doubleVal) == doubleVal,
               doubleVal >= Double(Int64.min),
               doubleVal <= Double(Int64.max),
               !num.stringValue.contains("."),
               !num.stringValue.contains("e"),
               !num.stringValue.contains("E")
            {
                return .integer(num.int64Value)
            }
            return .number(doubleVal)
        }
        if let str = any as? String {
            return .string(str)
        }
        if let arr = any as? [Any] {
            return .array(arr.map(fromFoundation))
        }
        if let dict = any as? [String: Any] {
            let sortedKeys = dict.keys.sorted()
            return .object(sortedKeys.compactMap { key in
                dict[key].map { (key, fromFoundation($0)) }
            })
        }
        return .string(String(describing: any))
    }

    public func toFoundation() -> Any {
        switch self {
        case .null: return NSNull()
        case .bool(let v): return v
        case .integer(let v): return v
        case .number(let v): return v
        case .string(let v): return v
        case .array(let arr): return arr.map { $0.toFoundation() }
        case .object(let pairs):
            var dict: [String: Any] = [:]
            dict.reserveCapacity(pairs.count)
            for (k, v) in pairs {
                dict[k] = v.toFoundation()
            }
            return dict
        }
    }

    // Convenience accessors
    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var objectPairs: [(String, JSONValue)]? {
        if case .object(let p) = self { return p }
        return nil
    }

    public subscript(key: String) -> JSONValue? {
        guard case .object(let pairs) = self else { return nil }
        return pairs.first(where: { $0.0 == key })?.1
    }

    /// Zero-allocation recursive UTF-8 byte count used for fast token estimation on multi-megabyte prompts.
    public var estimatedUTF8ByteCount: Int {
        switch self {
        case .string(let s):
            return s.utf8.count
        case .integer(let i):
            return String(i).utf8.count
        case .number(let d):
            return String(d).utf8.count
        case .bool(let b):
            return b ? 4 : 5
        case .null:
            return 0
        case .array(let arr):
            var total = 0
            for elem in arr {
                let c = elem.estimatedUTF8ByteCount
                if c > 0 {
                    total += c + 1
                }
            }
            return total > 0 ? total - 1 : 0
        case .object(let pairs):
            var total = 0
            for (idx, pair) in pairs.enumerated() {
                if idx > 0 { total += 1 }
                total += pair.0.utf8.count + 2 + pair.1.estimatedUTF8ByteCount
            }
            return total
        }
    }

    /// Collects at most `maxLength` preview characters without materializing multi-megabyte strings.
    public func plainTextPreview(maxLength: Int = 160) -> String {
        var buffer = ""
        buffer.reserveCapacity(min(maxLength + 4, 256))
        appendPreview(into: &buffer, remaining: maxLength)
        return buffer
    }

    private func appendPreview(into buffer: inout String, remaining: Int) {
        guard buffer.count < remaining else { return }
        switch self {
        case .string(let s):
            let need = remaining - buffer.count
            buffer.append(contentsOf: s.prefix(need))
        case .integer(let i):
            let need = remaining - buffer.count
            buffer.append(contentsOf: String(i).prefix(need))
        case .number(let d):
            let need = remaining - buffer.count
            buffer.append(contentsOf: String(d).prefix(need))
        case .bool(let b):
            let need = remaining - buffer.count
            buffer.append(contentsOf: (b ? "true" : "false").prefix(need))
        case .null:
            break
        case .array(let arr):
            for (idx, elem) in arr.enumerated() {
                if buffer.count >= remaining { break }
                if idx > 0 && !buffer.isEmpty {
                    buffer.append(" ")
                }
                elem.appendPreview(into: &buffer, remaining: remaining)
            }
        case .object(let pairs):
            for (idx, pair) in pairs.sorted(by: { $0.0 < $1.0 }).enumerated() {
                if buffer.count >= remaining { break }
                if idx > 0 && !buffer.isEmpty {
                    buffer.append(" ")
                }
                let prefixStr = "\(pair.0): "
                let need = remaining - buffer.count
                buffer.append(contentsOf: prefixStr.prefix(need))
                pair.1.appendPreview(into: &buffer, remaining: remaining)
            }
        }
    }

    /// Recursively collects plain text content for token estimation and similarity checks.
    public var plainTextSummary: String {
        switch self {
        case .string(let s):
            return s
        case .integer(let i):
            return String(i)
        case .number(let d):
            return String(d)
        case .bool(let b):
            return b ? "true" : "false"
        case .null:
            return ""
        case .array(let arr):
            return arr.map(\.plainTextSummary).filter { !$0.isEmpty }.joined(separator: "\n")
        case .object(let pairs):
            // Prioritize text-bearing fields cleanly.
            return pairs.sorted(by: { $0.0 < $1.0 })
                .map { "\($0.0): \($0.1.plainTextSummary)" }
                .joined(separator: " ")
        }
    }
}

/// Role classification of a canonical prompt segment.
public enum SegmentRole: String, Codable, Sendable, Equatable, Hashable {
    case system
    case tools
    case message
}

/// Records an explicit prompt cache breakpoint inside a request (e.g. Anthropic `cache_control`).
public struct CacheBreakpoint: Codable, Sendable, Equatable, Hashable {
    public let path: String
    public let type: String
    public let ttl: String?

    public init(path: String, type: String = "ephemeral", ttl: String? = nil) {
        self.path = path
        self.type = type
        self.ttl = ttl
    }

    public var isOneHourTTL: Bool {
        ttl == "1h" || ttl == "3600" || type == "ephemeral_1h"
    }
}

/// Maps a contiguous byte range in `CanonicalPrompt.canonicalBytes` back to a precise JSONPath.
public struct BytePathSpan: Codable, Sendable, Equatable, Hashable {
    public let startOffset: Int
    public let endOffset: Int
    public let jsonPath: String
    public let role: SegmentRole

    public init(startOffset: Int, endOffset: Int, jsonPath: String, role: SegmentRole) {
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.jsonPath = jsonPath
        self.role = role
    }
}

/// One structural segment (`system`, `tools`, or `messages[i]`) of a canonicalized LLM request.
public struct CanonicalSegment: Codable, Sendable, Equatable, Hashable {
    public let role: SegmentRole
    public let jsonPath: String
    public let subRole: String?
    public let value: JSONValue
    public let hasCacheControl: Bool
    public let cacheTTL: String?
    public let estimatedTokens: Int

    public init(
        role: SegmentRole,
        jsonPath: String,
        subRole: String? = nil,
        value: JSONValue,
        hasCacheControl: Bool = false,
        cacheTTL: String? = nil,
        estimatedTokens: Int
    ) {
        self.role = role
        self.jsonPath = jsonPath
        self.subRole = subRole
        self.value = value
        self.hasCacheControl = hasCacheControl
        self.cacheTTL = cacheTTL
        self.estimatedTokens = estimatedTokens
    }
}

/// Deterministic prompt representation used for exact byte-level prefix diffing & shadow replay.
public struct CanonicalPrompt: Codable, Sendable, Equatable {
    public let provider: ProviderKind
    public let model: String
    public let sessionKey: String
    public let timestamp: Date
    public let segments: [CanonicalSegment]
    public let cacheBreakpoints: [CacheBreakpoint]
    public let canonicalBytes: Data
    public let spans: [BytePathSpan]
    public let estimatedTokens: Int

    public init(
        provider: ProviderKind,
        model: String,
        sessionKey: String,
        timestamp: Date = Date(),
        segments: [CanonicalSegment],
        cacheBreakpoints: [CacheBreakpoint],
        canonicalBytes: Data,
        spans: [BytePathSpan],
        estimatedTokens: Int
    ) {
        self.provider = provider
        self.model = model
        self.sessionKey = sessionKey
        self.timestamp = timestamp
        self.segments = segments
        self.cacheBreakpoints = cacheBreakpoints
        self.canonicalBytes = canonicalBytes
        self.spans = spans
        self.estimatedTokens = estimatedTokens
    }

    public var systemSegments: [CanonicalSegment] {
        segments.filter { $0.role == .system }
    }

    public var toolSegments: [CanonicalSegment] {
        segments.filter { $0.role == .tools }
    }

    public var messageSegments: [CanonicalSegment] {
        segments.filter { $0.role == .message }
    }

    public var usesOneHourCacheTTL: Bool {
        cacheBreakpoints.contains(where: \.isOneHourTTL)
    }

    /// Finds the most specific (narrowest) JSONPath covering `byteOffset`.
    public func jsonPath(at byteOffset: Int) -> (path: String, role: SegmentRole)? {
        let clamped = max(0, min(byteOffset, max(0, canonicalBytes.count - 1)))
        let matching = spans.filter { clamped >= $0.startOffset && clamped < $0.endOffset }
        if let narrowest = matching.min(by: { ($0.endOffset - $0.startOffset) < ($1.endOffset - $1.startOffset) }) {
            return (narrowest.jsonPath, narrowest.role)
        }
        if let nearest = spans.last(where: { $0.startOffset <= byteOffset }) {
            return (nearest.jsonPath, nearest.role)
        }
        return segments.last.map { ($0.jsonPath, $0.role) }
    }
}

/// Byte-level divergence report comparing current turn vs previous turn in the same session.
public struct PrefixDiffResult: Codable, Sendable, Equatable {
    public let rootCause: RootCause
    public let firstDivergentByteOffset: Int?
    public let divergentJsonPath: String?
    public let beforeSnippet: String?
    public let afterSnippet: String?
    public let sharedPrefixBytes: Int
    public let previousBytesCount: Int
    public let currentBytesCount: Int
    public let expectedCacheableTokens: Int
    public let fixSuggestion: String

    public init(
        rootCause: RootCause,
        firstDivergentByteOffset: Int? = nil,
        divergentJsonPath: String? = nil,
        beforeSnippet: String? = nil,
        afterSnippet: String? = nil,
        sharedPrefixBytes: Int = 0,
        previousBytesCount: Int = 0,
        currentBytesCount: Int = 0,
        expectedCacheableTokens: Int = 0,
        fixSuggestion: String
    ) {
        self.rootCause = rootCause
        self.firstDivergentByteOffset = firstDivergentByteOffset
        self.divergentJsonPath = divergentJsonPath
        self.beforeSnippet = beforeSnippet
        self.afterSnippet = afterSnippet
        self.sharedPrefixBytes = sharedPrefixBytes
        self.previousBytesCount = previousBytesCount
        self.currentBytesCount = currentBytesCount
        self.expectedCacheableTokens = expectedCacheableTokens
        self.fixSuggestion = fixSuggestion
    }
}

/// Persisted trace record combining HTTP metadata, canonical prompt, token usage, diff diagnosis, and costs.
public struct TraceRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let provider: ProviderKind
    public let model: String
    public let sessionKey: String
    public let httpMethod: String
    public let requestPath: String
    public let statusCode: Int
    public let isStreaming: Bool
    public let ttftMs: Double?
    public let latencyMs: Double
    public let usage: TokenUsage
    public let cost: CostBreakdown
    public let diff: PrefixDiffResult
    public let canonicalPrompt: CanonicalPrompt?
    public let sanitizedHeaders: [String: String]

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        provider: ProviderKind,
        model: String,
        sessionKey: String,
        httpMethod: String = "POST",
        requestPath: String,
        statusCode: Int,
        isStreaming: Bool,
        ttftMs: Double? = nil,
        latencyMs: Double,
        usage: TokenUsage,
        cost: CostBreakdown,
        diff: PrefixDiffResult,
        canonicalPrompt: CanonicalPrompt? = nil,
        sanitizedHeaders: [String: String] = [:]
    ) {
        self.id = id
        self.timestamp = timestamp
        self.provider = provider
        self.model = model
        self.sessionKey = sessionKey
        self.httpMethod = httpMethod
        self.requestPath = requestPath
        self.statusCode = statusCode
        self.isStreaming = isStreaming
        self.ttftMs = ttftMs
        self.latencyMs = latencyMs
        self.usage = usage
        self.cost = cost
        self.diff = diff
        self.canonicalPrompt = canonicalPrompt
        self.sanitizedHeaders = sanitizedHeaders
    }
}
