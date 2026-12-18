import Darwin
import Foundation

/// Preserves exact HTTP header casing and ordering while enabling case-insensitive lookup.
public struct RawHTTPHeaders: Sendable, Equatable {
    public var pairs: [(name: String, value: String)]

    public init(_ pairs: [(name: String, value: String)] = []) {
        self.pairs = pairs
    }

    public static func == (lhs: RawHTTPHeaders, rhs: RawHTTPHeaders) -> Bool {
        guard lhs.pairs.count == rhs.pairs.count else { return false }
        return zip(lhs.pairs, rhs.pairs).allSatisfy {
            $0.0.name == $0.1.name && $0.0.value == $0.1.value
        }
    }

    public func firstValue(forCaseInsensitiveName target: String) -> String? {
        let lower = target.lowercased()
        return pairs.first(where: { $0.name.lowercased() == lower })?.value
    }

    public func values(forCaseInsensitiveName target: String) -> [String] {
        let lower = target.lowercased()
        return pairs.filter { $0.name.lowercased() == lower }.map(\.value)
    }

    public var dictionaryLastWins: [String: String] {
        var dict: [String: String] = [:]
        for pair in pairs {
            dict[pair.name] = pair.value
        }
        return dict
    }

    public static let hopByHopHeaderNames: Set<String> = [
        "host",
        "connection",
        "keep-alive",
        "proxy-authenticate",
        "proxy-authorization",
        "te",
        "trailer",
        "trailers",
        "transfer-encoding",
        "upgrade",
        "content-length"
    ]

    /// Returns headers safe to forward upstream, filtering ONLY hop-by-hop headers while preserving
    /// `Authorization`, `x-api-key`, `anthropic-version`, `anthropic-beta`, `content-type`, and all custom headers byte-for-byte.
    public func forwardableUpstreamHeaders() -> [(name: String, value: String)] {
        var dynamicHopByHop = Self.hopByHopHeaderNames
        for connValue in values(forCaseInsensitiveName: "connection") {
            for token in connValue.split(separator: ",") {
                let cleaned = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !cleaned.isEmpty {
                    dynamicHopByHop.insert(cleaned)
                }
            }
        }
        return pairs.filter { !dynamicHopByHop.contains($0.name.lowercased()) }
    }
}

/// Parsed inbound HTTP/1.x request from `NWConnection`.
public struct ParsedHTTPRequest: Sendable {
    public let method: String
    public let target: String
    public let httpVersion: String
    public let headers: RawHTTPHeaders
    public let body: Data
    public let shouldCloseAfterResponse: Bool

    public init(
        method: String,
        target: String,
        httpVersion: String,
        headers: RawHTTPHeaders,
        body: Data,
        shouldCloseAfterResponse: Bool
    ) {
        self.method = method
        self.target = target
        self.httpVersion = httpVersion
        self.headers = headers
        self.body = body
        self.shouldCloseAfterResponse = shouldCloseAfterResponse
    }
}

/// Resolved upstream route target and inferred LLM provider.
public struct ResolvedUpstreamRoute: Sendable, Equatable {
    public let provider: ProviderKind
    public let upstreamURL: URL
    public let sanitizedPath: String

    public init(provider: ProviderKind, upstreamURL: URL, sanitizedPath: String) {
        self.provider = provider
        self.upstreamURL = upstreamURL
        self.sanitizedPath = sanitizedPath
    }
}

/// Maps local proxy routes (`/anthropic/*`, `/openai/*`, `/gemini/*`, `/openrouter/*`, `/custom/<host>/*`)
/// to upstream HTTPS/HTTP targets.
public struct UpstreamRouter: Sendable {
    public let defaultUpstream: URL?
    public let providerOverrides: [ProviderKind: URL]
    /// When `true` (enforced automatically whenever `allowLAN == true`), `/custom/` routes require HTTPS
    /// and block loopback (`127.0.0.0/8`, `::1`, `localhost`), RFC1918 private networks, CGNAT, and ULA targets
    /// so LAN/Docker peers cannot pivot to internal or localhost services.
    public let restrictCustomToPublicHTTPS: Bool

    public static let defaultBases: [ProviderKind: URL] = [
        .anthropic: URL(string: "https://api.anthropic.com")!,
        .openai: URL(string: "https://api.openai.com")!,
        .gemini: URL(string: "https://generativelanguage.googleapis.com")!,
        .openrouter: URL(string: "https://openrouter.ai/api")!
    ]

    public init(
        defaultUpstream: URL? = nil,
        providerOverrides: [ProviderKind: URL] = [:],
        restrictCustomToPublicHTTPS: Bool = false
    ) {
        self.defaultUpstream = defaultUpstream
        self.providerOverrides = providerOverrides
        self.restrictCustomToPublicHTTPS = restrictCustomToPublicHTTPS
    }

    public func resolve(
        target: String,
        headers: RawHTTPHeaders,
        body: Data
    ) -> ResolvedUpstreamRoute? {
        let (rawPath, rawQuery) = splitPathAndQuery(target)

        // 1. Standard provider prefixes
        let prefixMap: [(prefix: String, provider: ProviderKind)] = [
            ("/anthropic", .anthropic),
            ("/openai", .openai),
            ("/gemini", .gemini),
            ("/openrouter", .openrouter)
        ]

        for entry in prefixMap {
            if rawPath == entry.prefix || rawPath.hasPrefix(entry.prefix + "/") {
                let subPath = String(rawPath.dropFirst(entry.prefix.count))
                let normalizedSubPath = subPath.isEmpty ? "/" : subPath
                let baseURL = providerOverrides[entry.provider]
                    ?? defaultUpstream
                    ?? Self.defaultBases[entry.provider]!
                guard let fullURL = appendPathAndQuery(base: baseURL, subPath: normalizedSubPath, query: rawQuery) else {
                    return nil
                }
                return ResolvedUpstreamRoute(
                    provider: entry.provider,
                    upstreamURL: fullURL,
                    sanitizedPath: PIIRedactor.sanitizeRequestPath(rawPath + (rawQuery.map { "?\($0)" } ?? ""))
                )
            }
        }

        // 2. `/custom/<host>/*` or `/custom/http/<host>/*` or `/custom/https/<host>/*`
        if rawPath.hasPrefix("/custom/") {
            let remainder = String(rawPath.dropFirst("/custom/".count))
            if let route = resolveCustomRoute(remainder: remainder, query: rawQuery, headers: headers, body: body) {
                return route
            }
        }

        // 3. Fallback when `--upstream` is explicitly configured for direct root paths (e.g. `/v1/messages`).
        if let baseURL = defaultUpstream {
            guard let fullURL = appendPathAndQuery(base: baseURL, subPath: rawPath, query: rawQuery) else {
                return nil
            }
            let inferred = inferProvider(path: rawPath, headers: headers, body: body)
            return ResolvedUpstreamRoute(
                provider: inferred,
                upstreamURL: fullURL,
                sanitizedPath: PIIRedactor.sanitizeRequestPath(target)
            )
        }

        return nil
    }

    private func resolveCustomRoute(
        remainder: String,
        query: String?,
        headers: RawHTTPHeaders,
        body: Data
    ) -> ResolvedUpstreamRoute? {
        let parts = remainder.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
        guard !parts.isEmpty, !parts[0].isEmpty else { return nil }

        let scheme: String
        let host: String
        let subPath: String

        let first = String(parts[0]).lowercased()
        if (first == "http" || first == "https"), parts.count >= 2, !parts[1].isEmpty {
            scheme = first
            host = String(parts[1])
            subPath = parts.count == 3 ? "/" + String(parts[2]) : "/"
        } else {
            host = String(parts[0])
            let lowerHost = host.lowercased()
            let isLoopback = lowerHost.hasPrefix("127.0.0.1")
                || lowerHost.hasPrefix("localhost")
                || lowerHost.hasPrefix("[::1]")
            scheme = isLoopback ? "http" : "https"
            if parts.count == 1 {
                subPath = "/"
            } else {
                subPath = "/" + parts.dropFirst().joined(separator: "/")
            }
        }

        guard !host.contains("@"),
              let baseURL = URL(string: "\(scheme)://\(host)"),
              let parsedHost = baseURL.host,
              !parsedHost.isEmpty,
              !Self.isBlockedCustomTarget(
                scheme: scheme,
                host: parsedHost,
                restrictToPublicHTTPS: restrictCustomToPublicHTTPS
              ),
              let fullURL = appendPathAndQuery(base: baseURL, subPath: subPath, query: query)
        else {
            return nil
        }
        let provider = inferProvider(path: subPath, headers: headers, body: body)
        return ResolvedUpstreamRoute(
            provider: provider,
            upstreamURL: fullURL,
            sanitizedPath: PIIRedactor.sanitizeRequestPath(subPath + (query.map { "?\($0)" } ?? ""))
        )
    }

    /// Evaluates whether a `/custom/` target should be rejected by the SSRF guard.
    /// Always blocks cloud metadata & link-local/unspecified targets (`169.254.0.0/16`, `fe80::/10`, `0.0.0.0`, `::`, metadata hostnames).
    /// When `restrictToPublicHTTPS == true` (LAN / `0.0.0.0` mode), also requires `https` and blocks loopback, RFC1918, CGNAT, ULA, and `.local`.
    public static func isBlockedCustomTarget(
        scheme: String,
        host: String,
        restrictToPublicHTTPS: Bool
    ) -> Bool {
        let normalizedScheme = scheme.lowercased()
        guard normalizedScheme == "http" || normalizedScheme == "https" else {
            return true
        }
        if restrictToPublicHTTPS && normalizedScheme != "https" {
            return true
        }

        var cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleanHost.hasPrefix("[") && cleanHost.hasSuffix("]") {
            cleanHost = String(cleanHost.dropFirst().dropLast())
        }
        if let zoneIdx = cleanHost.firstIndex(of: "%") {
            cleanHost = String(cleanHost[..<zoneIdx])
        }
        if cleanHost.hasSuffix(".") {
            cleanHost = String(cleanHost.dropLast())
        }
        guard !cleanHost.isEmpty else { return true }

        // Always block cloud metadata hostnames.
        if cleanHost == "metadata.google.internal"
            || cleanHost == "metadata.goog"
            || cleanHost == "metadata"
            || cleanHost == "instance-data"
        {
            return true
        }

        if restrictToPublicHTTPS {
            if cleanHost == "localhost"
                || cleanHost.hasSuffix(".localhost")
                || cleanHost.hasSuffix(".local")
                || cleanHost.hasSuffix(".internal")
            {
                return true
            }
        }

        // Check IPv4 (including octal/hex/integer forms via inet_aton).
        var ipv4Addr = in_addr()
        if inet_aton(cleanHost, &ipv4Addr) != 0 {
            let ip = UInt32(bigEndian: ipv4Addr.s_addr)
            return isBlockedIPv4(ip, blockPrivateAndLoopback: restrictToPublicHTTPS)
        }

        // Check IPv6 (including IPv4-mapped ::ffff:a.b.c.d).
        var ipv6Addr = in6_addr()
        if inet_pton(AF_INET6, cleanHost, &ipv6Addr) == 1 {
            let bytes: [UInt8] = withUnsafeBytes(of: &ipv6Addr) { Array($0) }
            guard bytes.count == 16 else { return true }

            // Unspecified :: (0:0:0:0:0:0:0:0)
            if bytes.allSatisfy({ $0 == 0 }) {
                return true
            }
            // Link-local fe80::/10 (always blocked)
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 {
                return true
            }
            // IPv4-mapped ::ffff:0:0/96
            let isIPv4Mapped = bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF
            if isIPv4Mapped {
                let mappedIP = (UInt32(bytes[12]) << 24)
                    | (UInt32(bytes[13]) << 16)
                    | (UInt32(bytes[14]) << 8)
                    | UInt32(bytes[15])
                return isBlockedIPv4(mappedIP, blockPrivateAndLoopback: restrictToPublicHTTPS)
            }

            if restrictToPublicHTTPS {
                // Loopback ::1
                let isLoopback = bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1
                if isLoopback { return true }
                // Unique Local Address fc00::/7
                if (bytes[0] & 0xFE) == 0xFC { return true }
            }
        }

        return false
    }

    private static func isBlockedIPv4(_ ip: UInt32, blockPrivateAndLoopback: Bool) -> Bool {
        let a = (ip >> 24) & 0xFF
        let b = (ip >> 16) & 0xFF

        // Always block 0.0.0.0/8 ("this network") and 169.254.0.0/16 (link-local / cloud IMDS metadata)
        if a == 0 { return true }
        if a == 169 && b == 254 { return true }

        if blockPrivateAndLoopback {
            if a == 127 { return true }                          // 127.0.0.0/8 loopback
            if a == 10 { return true }                           // 10.0.0.0/8 RFC1918
            if a == 172 && (16...31).contains(b) { return true } // 172.16.0.0/12 RFC1918
            if a == 192 && b == 168 { return true }              // 192.168.0.0/16 RFC1918
            if a == 100 && (64...127).contains(b) { return true } // 100.64.0.0/10 CGNAT
        }
        return false
    }

    private func inferProvider(path: String, headers: RawHTTPHeaders, body: Data) -> ProviderKind {
        if let explicit = headers.firstValue(forCaseInsensitiveName: "x-prefixlens-provider")?.lowercased(),
           let parsed = ProviderKind(rawValue: explicit)
        {
            return parsed
        }
        if headers.firstValue(forCaseInsensitiveName: "x-api-key") != nil
            || headers.firstValue(forCaseInsensitiveName: "anthropic-version") != nil
            || path.contains("/messages")
        {
            return .anthropic
        }
        if path.contains("/models/") || path.contains("generateContent") || headers.firstValue(forCaseInsensitiveName: "x-goog-api-key") != nil {
            return .gemini
        }
        if path.contains("/chat/completions") || path.contains("/responses") {
            return .openai
        }
        if !body.isEmpty, let json = try? JSONValue.parse(from: body) {
            if json["system"] != nil && json["messages"] != nil { return .anthropic }
            if json["contents"] != nil || json["systemInstruction"] != nil { return .gemini }
            if json["messages"] != nil || json["input"] != nil { return .openai }
        }
        return .custom
    }

    private func splitPathAndQuery(_ target: String) -> (String, String?) {
        guard let qIndex = target.firstIndex(of: "?") else {
            return (target.isEmpty ? "/" : target, nil)
        }
        let path = String(target[..<qIndex])
        let query = String(target[target.index(after: qIndex)...])
        return (path.isEmpty ? "/" : path, query)
    }

    private func appendPathAndQuery(base: URL, subPath: String, query: String?) -> URL? {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let basePath = components.path == "/" ? "" : components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleanedSub = subPath.hasPrefix("/") ? subPath : "/" + subPath
        if basePath.isEmpty {
            components.path = cleanedSub
        } else {
            components.path = "/" + basePath + (cleanedSub == "/" ? "" : cleanedSub)
        }
        if let query, !query.isEmpty {
            components.percentEncodedQuery = query
        }
        return components.url
    }
}

/// Incremental HTTP/1.1 request parser supporting keep-alive pipelines, `Content-Length`, and chunked transfer bodies.
public struct HTTPRequestParser: Sendable {
    public static let defaultMaxBodyBytes: Int = 64 * 1024 * 1024 // 64 MiB hard cap

    public enum ParseState: Sendable {
        case needMoreData
        case expect100Continue
        case complete(ParsedHTTPRequest)
        case payloadTooLarge(String)
        case invalid(String)
    }

    public let maxBodyBytes: Int
    private var buffer = Data()
    private var headerLength: Int?
    private var method: String = ""
    private var target: String = ""
    private var httpVersion: String = "HTTP/1.1"
    private var headers = RawHTTPHeaders()
    private var contentLength: Int?
    private var isChunked: Bool = false
    private var sent100Continue: Bool = false
    private var shouldClose: Bool = false

    public init(maxBodyBytes: Int = defaultMaxBodyBytes) {
        self.maxBodyBytes = max(1, maxBodyBytes)
    }

    public mutating func append(_ chunk: Data) {
        if !chunk.isEmpty {
            buffer.append(chunk)
        }
    }

    public mutating func nextEvent() -> ParseState {
        if headerLength == nil {
            guard let delimiterRange = buffer.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A])) else {
                if buffer.count > 128 * 1024 {
                    return .invalid("HTTP headers exceed 128KB limit")
                }
                return .needMoreData
            }

            let headerData = buffer[buffer.startIndex..<delimiterRange.lowerBound]
            guard let headerString = String(data: headerData, encoding: .utf8)
                ?? String(data: headerData, encoding: .isoLatin1)
            else {
                return .invalid("Malformed HTTP header encoding")
            }

            let lines = headerString.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else {
                return .invalid("Empty request line")
            }
            let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count >= 2 else {
                return .invalid("Malformed HTTP request line: \(requestLine)")
            }

            self.method = String(parts[0]).uppercased()
            self.target = String(parts[1])
            self.httpVersion = parts.count >= 3 ? String(parts[2]) : "HTTP/1.1"

            var parsedPairs: [(String, String)] = []
            for line in lines.dropFirst() where !line.isEmpty {
                if let colon = line.firstIndex(of: ":") {
                    let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
                    let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                    parsedPairs.append((name, value))
                }
            }
            self.headers = RawHTTPHeaders(parsedPairs)
            self.headerLength = delimiterRange.upperBound - buffer.startIndex

            let te = headers.firstValue(forCaseInsensitiveName: "transfer-encoding")?.lowercased() ?? ""
            self.isChunked = te.contains("chunked")
            if !isChunked, let clStr = headers.firstValue(forCaseInsensitiveName: "content-length") {
                let trimmedCL = clStr.trimmingCharacters(in: .whitespaces)
                guard let cl = Int(trimmedCL), cl >= 0 else {
                    return .invalid("Invalid Content-Length header: \(clStr)")
                }
                if cl > maxBodyBytes {
                    return .payloadTooLarge("Request Content-Length \(cl) bytes exceeds maximum allowed \(maxBodyBytes) bytes")
                }
                self.contentLength = cl
            } else {
                self.contentLength = nil
            }

            let conn = headers.firstValue(forCaseInsensitiveName: "connection")?.lowercased() ?? ""
            if httpVersion == "HTTP/1.0" {
                self.shouldClose = !conn.contains("keep-alive")
            } else {
                self.shouldClose = conn.contains("close")
            }

            // Drop header bytes from buffer.
            buffer.removeSubrange(buffer.startIndex..<delimiterRange.upperBound)

            if !sent100Continue,
               let expect = headers.firstValue(forCaseInsensitiveName: "expect")?.lowercased(),
               expect.contains("100-continue")
            {
                sent100Continue = true
                return .expect100Continue
            }
        }

        if isChunked {
            switch parseChunkedBody() {
            case .incomplete:
                if buffer.count > maxBodyBytes + 64 * 1024 {
                    return .payloadTooLarge("Chunked request buffer exceeds maximum allowed \(maxBodyBytes) bytes")
                }
                return .needMoreData
            case .payloadTooLarge(let msg):
                return .payloadTooLarge(msg)
            case .error(let msg):
                return .invalid(msg)
            case .complete(let body):
                let req = ParsedHTTPRequest(
                    method: method,
                    target: target,
                    httpVersion: httpVersion,
                    headers: headers,
                    body: body,
                    shouldCloseAfterResponse: shouldClose
                )
                resetForNextRequest()
                return .complete(req)
            }
        }

        let expectedLen = contentLength ?? 0
        if expectedLen > maxBodyBytes {
            return .payloadTooLarge("Request Content-Length \(expectedLen) bytes exceeds maximum allowed \(maxBodyBytes) bytes")
        }
        if buffer.count < expectedLen {
            return .needMoreData
        }

        let body: Data
        if expectedLen == 0 {
            body = Data()
        } else {
            let endIdx = buffer.index(buffer.startIndex, offsetBy: expectedLen)
            body = Data(buffer[buffer.startIndex..<endIdx])
            buffer.removeSubrange(buffer.startIndex..<endIdx)
        }

        let req = ParsedHTTPRequest(
            method: method,
            target: target,
            httpVersion: httpVersion,
            headers: headers,
            body: body,
            shouldCloseAfterResponse: shouldClose
        )
        resetForNextRequest()
        return .complete(req)
    }

    private mutating func resetForNextRequest() {
        headerLength = nil
        method = ""
        target = ""
        httpVersion = "HTTP/1.1"
        headers = RawHTTPHeaders()
        contentLength = nil
        isChunked = false
        sent100Continue = false
        shouldClose = false
    }

    private enum ChunkParseResult {
        case incomplete
        case complete(Data)
        case payloadTooLarge(String)
        case error(String)
    }

    private mutating func parseChunkedBody() -> ChunkParseResult {
        var cursor = buffer.startIndex
        var assembled = Data()
        let crlf = Data([0x0D, 0x0A])

        while true {
            guard let lineEnd = buffer[cursor...].range(of: crlf) else {
                return .incomplete
            }
            let sizeSlice = buffer[cursor..<lineEnd.lowerBound]
            let sizeStr = String(decoding: sizeSlice, as: UTF8.self)
                .split(separator: ";", maxSplits: 1)[0]
                .trimmingCharacters(in: .whitespaces)
            guard let chunkSize = Int(sizeStr, radix: 16), chunkSize >= 0 else {
                return .error("Invalid HTTP chunk size: \(sizeStr)")
            }
            if chunkSize > maxBodyBytes || assembled.count > maxBodyBytes - chunkSize {
                return .payloadTooLarge("Chunked request body exceeds maximum allowed \(maxBodyBytes) bytes")
            }
            cursor = lineEnd.upperBound

            if chunkSize == 0 {
                // Consume optional trailing headers ending with empty CRLF line.
                if buffer[cursor...].starts(with: crlf) {
                    cursor = buffer.index(cursor, offsetBy: 2)
                    buffer.removeSubrange(buffer.startIndex..<cursor)
                    return .complete(assembled)
                }
                guard let trailerEnd = buffer[cursor...].range(of: Data([0x0D, 0x0A, 0x0D, 0x0A])) else {
                    return .incomplete
                }
                cursor = trailerEnd.upperBound
                buffer.removeSubrange(buffer.startIndex..<cursor)
                return .complete(assembled)
            }

            let neededAfterCursor = chunkSize + 2
            guard buffer.distance(from: cursor, to: buffer.endIndex) >= neededAfterCursor else {
                return .incomplete
            }
            let dataEnd = buffer.index(cursor, offsetBy: chunkSize)
            assembled.append(buffer[cursor..<dataEnd])
            let crlfEnd = buffer.index(dataEnd, offsetBy: 2)
            guard buffer[dataEnd..<crlfEnd] == crlf else {
                return .error("Missing CRLF after HTTP chunk payload")
            }
            cursor = crlfEnd
        }
    }
}
