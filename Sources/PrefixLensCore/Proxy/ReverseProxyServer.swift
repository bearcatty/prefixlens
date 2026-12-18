import Darwin
import Foundation
import Network
import os
import zlib

/// Security and startup errors for the zero-MITM local HTTP reverse proxy.
public enum ReverseProxyError: Error, LocalizedError, Sendable, Equatable {
    case nonLoopbackHostNotAllowed(String)

    public var errorDescription: String? {
        switch self {
        case .nonLoopbackHostNotAllowed(let host):
            return "Refusing to bind non-loopback host '\(host)'. PrefixLens only binds to loopback (127.0.0.1, localhost, ::1) unless Allow LAN / Docker (0.0.0.0) is explicitly enabled."
        }
    }
}

/// Configuration for the zero-MITM local HTTP reverse proxy.
public struct ProxyConfiguration: Sendable {
    public let host: String
    public let port: UInt16
    public let allowLAN: Bool
    public let defaultUpstream: URL?
    public let providerOverrides: [ProviderKind: URL]

    public static func isLoopbackHost(_ host: String) -> Bool {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized == "127.0.0.1" || normalized == "localhost" || normalized == "::1"
    }

    /// Detects active non-loopback IPv4 LAN addresses (preferring Wi-Fi/Ethernet `en0`, `en*`),
    /// skipping link-local `169.254.x.x` addresses.
    public static func detectLocalLANIPAddresses() -> [String] {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let firstAddr = ifaddrPointer else {
            return []
        }
        defer { freeifaddrs(ifaddrPointer) }

        var candidates: [(priority: Int, ip: String)] = []
        var seen: Set<String> = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr

        while let ptr = cursor {
            let interface = ptr.pointee
            let flags = Int32(interface.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUp && isRunning && !isLoopback,
               let addr = interface.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET)
            {
                var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let res = getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &hostBuffer,
                    socklen_t(hostBuffer.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if res == 0 {
                    let utf8Bytes = hostBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                    let ip = String(decoding: utf8Bytes, as: UTF8.self)
                    if !ip.isEmpty && !ip.hasPrefix("127.") && !ip.hasPrefix("169.254.") && !seen.contains(ip) {
                        seen.insert(ip)
                        let name = String(cString: interface.ifa_name)
                        let priority: Int
                        if name == "en0" {
                            priority = 0
                        } else if name.hasPrefix("en") {
                            priority = 1
                        } else if name.hasPrefix("bridge") {
                            priority = 2
                        } else {
                            priority = 3
                        }
                        candidates.append((priority, ip))
                    }
                }
            }
            cursor = interface.ifa_next
        }

        return candidates.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.ip < rhs.ip
        }.map(\.ip)
    }

    public static func primaryLANIPAddress() -> String? {
        detectLocalLANIPAddresses().first
    }

    public init(
        host: String? = nil,
        port: UInt16 = 4141,
        allowLAN: Bool = false,
        defaultUpstream: URL? = nil,
        providerOverrides: [ProviderKind: URL] = [:]
    ) {
        self.host = host ?? (allowLAN ? "0.0.0.0" : "127.0.0.1")
        self.port = port
        self.allowLAN = allowLAN
        self.defaultUpstream = defaultUpstream
        self.providerOverrides = providerOverrides
    }
}

/// Decompresses `gzip` / `x-gzip` / `deflate` HTTP request bodies for offline prompt analysis
/// while leaving upstream forwarding bytes untouched (zero-MITM).
public enum HTTPBodyDecompressor {
    public static let defaultMaxOutputBytes = 64 * 1024 * 1024

    public static func decompressIfNeeded(
        _ data: Data,
        contentEncoding: String?,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) -> Data {
        guard !data.isEmpty, let rawEncoding = contentEncoding?.trimmingCharacters(in: .whitespacesAndNewlines), !rawEncoding.isEmpty else {
            return data
        }

        let encodings = rawEncoding
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && $0 != "identity" }

        guard !encodings.isEmpty else { return data }

        var current = data
        // RFC 9110: Content-Encoding lists codings in the order applied; decode right-to-left.
        for encoding in encodings.reversed() {
            switch encoding {
            case "gzip", "x-gzip":
                guard let inflated = inflate(current, windowBits: MAX_WBITS + 32, maxOutputBytes: maxOutputBytes) else {
                    return data
                }
                current = inflated
            case "deflate":
                // Try RFC 1950 zlib-wrapped deflate first, then RFC 1951 raw deflate.
                if let inflated = inflate(current, windowBits: MAX_WBITS, maxOutputBytes: maxOutputBytes)
                    ?? inflate(current, windowBits: -MAX_WBITS, maxOutputBytes: maxOutputBytes)
                {
                    current = inflated
                } else {
                    return data
                }
            default:
                // Unknown/unsupported coding (e.g. zstd/br): return original untouched.
                return data
            }
        }
        return current
    }

    private static func inflate(_ input: Data, windowBits: Int32, maxOutputBytes: Int) -> Data? {
        guard !input.isEmpty else { return Data() }

        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream,
            windowBits,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { return nil }
        defer { inflateEnd(&stream) }

        var output = Data()
        output.reserveCapacity(min(maxOutputBytes, max(1024, input.count * 4)))
        let chunkSize = 32_768
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        let success: Bool = input.withUnsafeBytes { rawInput -> Bool in
            guard let baseAddr = rawInput.bindMemory(to: Bytef.self).baseAddress else {
                return false
            }
            var offset = 0
            let totalCount = input.count

            while offset < totalCount {
                let remaining = totalCount - offset
                let step = min(remaining, Int(uInt.max))
                stream.next_in = UnsafeMutablePointer(mutating: baseAddr.advanced(by: offset))
                stream.avail_in = uInt(step)

                while true {
                    var status: Int32 = Z_OK
                    let produced: Int = buffer.withUnsafeMutableBytes { outBuf in
                        stream.next_out = outBuf.bindMemory(to: Bytef.self).baseAddress
                        stream.avail_out = uInt(chunkSize)
                        status = zlib.inflate(&stream, Z_NO_FLUSH)
                        return chunkSize - Int(stream.avail_out)
                    }

                    if produced > 0 {
                        if output.count + produced > maxOutputBytes {
                            return false
                        }
                        output.append(contentsOf: buffer[0..<produced])
                    }

                    if status == Z_STREAM_END {
                        let consumedInChunk = step - Int(stream.avail_in)
                        offset += consumedInChunk
                        if offset < totalCount && windowBits == MAX_WBITS + 32 {
                            // Support concatenated multi-member gzip streams.
                            guard inflateReset(&stream) == Z_OK else { return false }
                            break
                        }
                        return true
                    } else if status == Z_OK {
                        if stream.avail_out == 0 {
                            continue
                        }
                        let consumedInChunk = step - Int(stream.avail_in)
                        offset += consumedInChunk
                        break
                    } else if status == Z_BUF_ERROR && stream.avail_in == 0 {
                        let consumedInChunk = step - Int(stream.avail_in)
                        offset += consumedInChunk
                        break
                    } else {
                        return false
                    }
                }
            }
            return false
        }

        return success ? output : nil
    }
}

/// Captures timing, usage, and streaming outcome from a proxied upstream call.
private struct StreamOutcome: Sendable {
    let statusCode: Int
    let isSSE: Bool
    let ttftMs: Double?
    let latencyMs: Double
    let usage: ExtractedUsage
    let headersSent: Bool
    let transportErrorDescription: String?
}

/// Serializes prompt diffing, cost attribution, and SQLite WAL persistence off the critical streaming path.
private actor TraceAnalysisPipeline {
    private let store: TraceStore
    private var latestByExactKey: [String: CanonicalPrompt] = [:]
    private var latestBySessionKey: [String: CanonicalPrompt] = [:]
    private var pendingCount = 0
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private let onTrace: (@Sendable (TraceRecord) -> Void)?

    init(store: TraceStore, onTrace: (@Sendable (TraceRecord) -> Void)?) {
        self.store = store
        self.onTrace = onTrace
    }

    func beginTracking() {
        pendingCount += 1
    }

    func record(
        provider: ProviderKind,
        method: String,
        sanitizedPath: String,
        requestHeaders: RawHTTPHeaders,
        requestBody: Data,
        outcome: StreamOutcome,
        timestamp: Date,
        alreadyTracked: Bool = false
    ) async {
        if !alreadyTracked {
            pendingCount += 1
        }
        defer {
            pendingCount -= 1
            if pendingCount == 0 {
                let waiters = idleWaiters
                idleWaiters.removeAll()
                for waiter in waiters {
                    waiter.resume()
                }
            }
        }

        let headerDict = requestHeaders.dictionaryLastWins
        let contentEncoding = requestHeaders.firstValue(forCaseInsensitiveName: "content-encoding")
        let decodedRequestBody = HTTPBodyDecompressor.decompressIfNeeded(
            requestBody,
            contentEncoding: contentEncoding
        )
        let extractedPrompt = CanonicalPromptExtractor.extract(
            provider: provider,
            requestPath: sanitizedPath,
            body: decodedRequestBody,
            headers: headerDict,
            timestamp: timestamp
        )

        let model = outcome.usage.model ?? extractedPrompt?.model ?? "unknown"
        let sessionKey = extractedPrompt?.sessionKey
            ?? resolveSessionFromHeaders(requestHeaders)
            ?? "default"

        let resolvedPrompt: CanonicalPrompt?
        if let extractedPrompt, extractedPrompt.model != model, !model.isEmpty, model != "unknown" {
            resolvedPrompt = CanonicalPrompt(
                provider: extractedPrompt.provider,
                model: model,
                sessionKey: extractedPrompt.sessionKey,
                timestamp: extractedPrompt.timestamp,
                segments: extractedPrompt.segments,
                cacheBreakpoints: extractedPrompt.cacheBreakpoints,
                canonicalBytes: extractedPrompt.canonicalBytes,
                spans: extractedPrompt.spans,
                estimatedTokens: extractedPrompt.estimatedTokens
            )
        } else {
            resolvedPrompt = extractedPrompt
        }

        var diffResult = PrefixDiffResult(
            rootCause: .cacheHit,
            fixSuggestion: RootCause.cacheHit.remediationSuggestion(for: provider, path: nil)
        )

        if let currentPrompt = resolvedPrompt {
            let previous = try? await lookupPrevious(
                provider: provider,
                model: currentPrompt.model,
                sessionKey: currentPrompt.sessionKey
            )
            diffResult = PrefixDiffEngine.diagnose(
                previous: previous,
                current: currentPrompt,
                usage: outcome.usage.usage
            )

            latestByExactKey["\(provider.rawValue)|\(currentPrompt.model)|\(currentPrompt.sessionKey)"] = currentPrompt
            latestBySessionKey["\(provider.rawValue)|\(currentPrompt.sessionKey)"] = currentPrompt
        }

        let expectedTokens = diffResult.expectedCacheableTokens > 0
            ? diffResult.expectedCacheableTokens
            : (resolvedPrompt?.estimatedTokens ?? outcome.usage.usage.totalPromptTokens)

        let cost = CostCalculator.calculate(
            usage: outcome.usage.usage,
            model: model,
            rootCause: diffResult.rootCause,
            expectedCacheableTokens: expectedTokens,
            usesOneHourCacheTTL: resolvedPrompt?.usesOneHourCacheTTL ?? false
        )

        let trace = TraceRecord(
            timestamp: timestamp,
            provider: provider,
            model: model,
            sessionKey: sessionKey,
            httpMethod: method,
            requestPath: sanitizedPath,
            statusCode: outcome.statusCode,
            isStreaming: outcome.isSSE,
            ttftMs: outcome.ttftMs,
            latencyMs: outcome.latencyMs,
            usage: outcome.usage.usage,
            cost: cost,
            diff: diffResult,
            canonicalPrompt: resolvedPrompt,
            sanitizedHeaders: PIIRedactor.sanitizeHeaders(headerDict)
        )

        try? await store.insert(trace)
        onTrace?(trace)
    }

    func waitUntilIdle() async {
        if pendingCount == 0 { return }
        await withCheckedContinuation { continuation in
            idleWaiters.append(continuation)
        }
    }

    func reset() {
        latestByExactKey.removeAll()
        latestBySessionKey.removeAll()
    }

    private func lookupPrevious(
        provider: ProviderKind,
        model: String,
        sessionKey: String
    ) async throws -> CanonicalPrompt? {
        let exactKey = "\(provider.rawValue)|\(model)|\(sessionKey)"
        let sessionOnlyKey = "\(provider.rawValue)|\(sessionKey)"

        if let exact = latestByExactKey[exactKey] {
            if let latestSession = latestBySessionKey[sessionOnlyKey],
               latestSession.timestamp > exact.timestamp
            {
                return latestSession
            }
            return exact
        }
        if let latestSession = latestBySessionKey[sessionOnlyKey] {
            return latestSession
        }
        return try await store.previousPrompt(provider: provider, model: model, sessionKey: sessionKey)
    }

    private func resolveSessionFromHeaders(_ headers: RawHTTPHeaders) -> String? {
        for key in ["x-prefixlens-session", "x-session-id", "x-conversation-id"] {
            if let val = headers.firstValue(forCaseInsensitiveName: key), !val.isEmpty {
                return val
            }
        }
        return nil
    }
}

/// Thread-safe per-stream state handling immediate zero-buffering socket writes.
private final class StreamTaskState: @unchecked Sendable {
    private struct MutableState {
        var headersSent = false
        var isChunkedResponse = false
        var isBodyless = false
        var isSSE = false
        var statusCode = 502
        var firstChunkNano: UInt64?
        var accumulator: UsageExtractor.StreamAccumulator
        var completed = false
        var resolvedOutcome: StreamOutcome?
        var continuation: CheckedContinuation<StreamOutcome, Never>?
    }

    private let lock: OSAllocatedUnfairLock<MutableState>
    private let connection: NWConnection
    private let sendQueue: DispatchQueue
    private let requestMethod: String
    private let shouldCloseConnection: Bool
    private let startNano: UInt64

    init(
        connection: NWConnection,
        provider: ProviderKind,
        requestMethod: String,
        shouldCloseConnection: Bool
    ) {
        self.connection = connection
        self.sendQueue = DispatchQueue(label: "prefixlens.proxy.stream.write", qos: .userInteractive)
        self.requestMethod = requestMethod
        self.shouldCloseConnection = shouldCloseConnection
        self.startNano = DispatchTime.now().uptimeNanoseconds
        self.lock = OSAllocatedUnfairLock(initialState: MutableState(
            accumulator: UsageExtractor.StreamAccumulator(provider: provider)
        ))
    }

    func awaitOutcome() async -> StreamOutcome {
        await withCheckedContinuation { continuation in
            let immediateOutcome = lock.withLock { state -> StreamOutcome? in
                if let resolved = state.resolvedOutcome {
                    return resolved
                }
                state.continuation = continuation
                return nil
            }
            if let immediateOutcome {
                continuation.resume(returning: immediateOutcome)
            }
        }
    }

    private func deliverOutcome(_ outcome: StreamOutcome) {
        let continuation = lock.withLock { state -> CheckedContinuation<StreamOutcome, Never>? in
            if state.resolvedOutcome != nil {
                return nil
            }
            state.resolvedOutcome = outcome
            let cont = state.continuation
            state.continuation = nil
            return cont
        }
        continuation?.resume(returning: outcome)
    }

    func handleResponse(_ response: URLResponse) {
        guard let http = response as? HTTPURLResponse else { return }

        let status = http.statusCode
        let bodyless = (requestMethod == "HEAD") || (status >= 100 && status < 200) || status == 204 || status == 304

        var contentType = ""
        var hasContentEncoding = false
        var hasContentLength = false
        var hasChunkedTE = false

        var sanitizedHeaderLines: [(String, String)] = []
        let skipSet: Set<String> = [
            "transfer-encoding",
            "connection",
            "keep-alive",
            "proxy-authenticate",
            "proxy-authorization",
            "te",
            "trailer",
            "trailers",
            "upgrade"
        ]

        for (rawKey, rawVal) in http.allHeaderFields {
            let key = String(describing: rawKey)
            let val = String(describing: rawVal)
            let lower = key.lowercased()

            if lower == "content-type" {
                contentType = val.lowercased()
            } else if lower == "content-encoding" {
                hasContentEncoding = true
                continue // URLSession transparently decodes compressed bodies.
            } else if lower == "content-length" {
                hasContentLength = true
            } else if lower == "transfer-encoding" && val.lowercased().contains("chunked") {
                hasChunkedTE = true
            }

            if skipSet.contains(lower) {
                continue
            }
            sanitizedHeaderLines.append((key, val))
        }

        let sse = contentType.contains("text/event-stream")
        let chunked = !bodyless && (sse || hasContentEncoding || hasChunkedTE || !hasContentLength)

        if chunked {
            sanitizedHeaderLines.removeAll { $0.0.lowercased() == "content-length" }
            sanitizedHeaderLines.append(("Transfer-Encoding", "chunked"))
        }
        sanitizedHeaderLines.append(("Connection", shouldCloseConnection ? "close" : "keep-alive"))

        let reason = Self.httpReasonPhrase(for: status)
        var headerText = "HTTP/1.1 \(status) \(reason)\r\n"
        for (k, v) in sanitizedHeaderLines {
            headerText += "\(k): \(v)\r\n"
        }
        headerText += "\r\n"
        let headerBytes = Data(headerText.utf8)

        lock.withLock { state in
            state.headersSent = true
            state.statusCode = status
            state.isBodyless = bodyless
            state.isSSE = sse
            state.isChunkedResponse = chunked
        }

        sendQueue.async { [connection] in
            connection.send(content: headerBytes, completion: .idempotent)
        }
    }

    func handleData(_ data: Data) {
        guard !data.isEmpty else { return }
        let nowNano = DispatchTime.now().uptimeNanoseconds

        let (chunked, bodyless, sse) = lock.withLock { state -> (Bool, Bool, Bool) in
            if state.firstChunkNano == nil {
                state.firstChunkNano = nowNano
            }
            state.accumulator.feed(data, isSSE: state.isSSE)
            return (state.isChunkedResponse, state.isBodyless, state.isSSE)
        }

        _ = sse
        guard !bodyless else { return }

        let wireData: Data
        if chunked {
            let prefix = Data("\(String(data.count, radix: 16))\r\n".utf8)
            var framed = Data(capacity: prefix.count + data.count + 2)
            framed.append(prefix)
            framed.append(data)
            framed.append(contentsOf: [0x0D, 0x0A])
            wireData = framed
        } else {
            wireData = data
        }

        // Write immediately to client socket with zero buffering.
        sendQueue.async { [connection] in
            connection.send(content: wireData, completion: .idempotent)
        }
    }

    func handleCompletion(error: Error?) {
        let endNano = DispatchTime.now().uptimeNanoseconds

        let snapshot = lock.withLock { state -> (
            alreadyDone: Bool,
            headersSent: Bool,
            isChunked: Bool,
            isBodyless: Bool,
            isSSE: Bool,
            statusCode: Int,
            ttftMs: Double?,
            latencyMs: Double,
            extracted: ExtractedUsage
        ) in
            if state.completed {
                return (true, state.headersSent, false, true, state.isSSE, state.statusCode, nil, 0, ExtractedUsage(usage: .zero))
            }
            state.completed = true
            let latencyMs = Double(endNano - startNano) / 1_000_000.0
            let ttftMs = state.firstChunkNano.map { Double($0 - startNano) / 1_000_000.0 }
            let extracted = state.accumulator.finalize(isSSE: state.isSSE)
            return (
                false,
                state.headersSent,
                state.isChunkedResponse,
                state.isBodyless,
                state.isSSE,
                state.statusCode,
                ttftMs,
                latencyMs,
                extracted
            )
        }

        if snapshot.alreadyDone { return }

        let outcome = StreamOutcome(
            statusCode: snapshot.headersSent ? snapshot.statusCode : 502,
            isSSE: snapshot.isSSE,
            ttftMs: snapshot.ttftMs,
            latencyMs: snapshot.latencyMs,
            usage: snapshot.extracted,
            headersSent: snapshot.headersSent,
            transportErrorDescription: error?.localizedDescription
        )

        if let error {
            if !snapshot.headersSent {
                let errPayload = Self.makeJSONErrorResponse(
                    status: 502,
                    message: "Upstream error: \(error.localizedDescription)",
                    closeConnection: true
                )
                sendQueue.async { [connection] in
                    connection.send(content: errPayload, completion: .contentProcessed { _ in
                        self.deliverOutcome(outcome)
                    })
                }
            } else {
                // Close connection mid-stream rather than emitting an erroneous clean `0\r\n\r\n` terminator.
                sendQueue.async {
                    self.deliverOutcome(outcome)
                }
            }
            return
        }

        if snapshot.headersSent && snapshot.isChunked && !snapshot.isBodyless {
            let terminator = Data("0\r\n\r\n".utf8)
            sendQueue.async { [connection] in
                connection.send(content: terminator, completion: .contentProcessed { _ in
                    self.deliverOutcome(outcome)
                })
            }
        } else {
            sendQueue.async { [connection] in
                connection.send(content: Data(), completion: .contentProcessed { _ in
                    self.deliverOutcome(outcome)
                })
            }
        }
    }

    static func makeJSONErrorResponse(status: Int, message: String, closeConnection: Bool) -> Data {
        let escaped = message
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let body = Data("{\"error\":{\"message\":\"\(escaped)\",\"type\":\"prefixlens_proxy_error\"}}\n".utf8)
        let reason = httpReasonPhrase(for: status)
        let connHeader = closeConnection ? "close" : "keep-alive"
        let header = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: \(connHeader)\r\n\r\n"
        var full = Data(header.utf8)
        full.append(body)
        return full
    }

    static func httpReasonPhrase(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 201: return "Created"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 304: return "Not Modified"
        case 307: return "Temporary Redirect"
        case 308: return "Permanent Redirect"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 408: return "Request Timeout"
        case 413: return "Payload Too Large"
        case 429: return "Too Many Requests"
        case 500: return "Internal Server Error"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 504: return "Gateway Timeout"
        default: return HTTPURLResponse.localizedString(forStatusCode: status).capitalized
        }
    }
}

/// `URLSessionDataDelegate` bridging upstream chunks directly to active `StreamTaskState` instances.
private final class ProxySessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let tasks = OSAllocatedUnfairLock<[Int: StreamTaskState]>(initialState: [:])

    func register(taskIdentifier: Int, state: StreamTaskState) {
        tasks.withLock { map in
            map[taskIdentifier] = state
        }
    }

    func unregister(taskIdentifier: Int) {
        _ = tasks.withLock { map in
            map.removeValue(forKey: taskIdentifier)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Reverse proxy transparent behavior: return 3xx directly to client without stripping Authorization on redirect.
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let state = tasks.withLock { $0[dataTask.taskIdentifier] }
        state?.handleResponse(response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let state = tasks.withLock { $0[dataTask.taskIdentifier] }
        state?.handleData(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let state = tasks.withLock { map in
            map.removeValue(forKey: task.taskIdentifier)
        }
        state?.handleCompletion(error: error)
    }
}

/// Zero-MITM `localhost` HTTP/1.1 reverse proxy built on `Network.framework` (`NWListener`)
/// and `URLSessionDataDelegate` for sub-2ms zero-buffering SSE passthrough.
public final class ReverseProxyServer: @unchecked Sendable {
    public let configuration: ProxyConfiguration
    public let store: TraceStore
    public let router: UpstreamRouter

    private let listenerQueue = DispatchQueue(label: "prefixlens.proxy.listener", qos: .userInteractive)
    private let delegate = ProxySessionDelegate()
    private let session: URLSession
    private let pipeline: TraceAnalysisPipeline

    private let stateLock = OSAllocatedUnfairLock<ServerState>(initialState: ServerState())

    private struct ServerState {
        var listener: NWListener?
        var boundPort: UInt16 = 0
        var activeConnections: [ObjectIdentifier: NWConnection] = [:]
        var isStopped = false
        var cancelWaiters: [@Sendable () -> Void] = []
    }

    public init(
        configuration: ProxyConfiguration = ProxyConfiguration(),
        store: TraceStore,
        allowLAN: Bool? = nil,
        onTrace: (@Sendable (TraceRecord) -> Void)? = nil
    ) {
        let resolvedAllowLAN = allowLAN ?? configuration.allowLAN
        let resolvedHost: String
        if allowLAN == true && !configuration.allowLAN && ProxyConfiguration.isLoopbackHost(configuration.host) {
            resolvedHost = "0.0.0.0"
        } else {
            resolvedHost = configuration.host
        }
        self.configuration = ProxyConfiguration(
            host: resolvedHost,
            port: configuration.port,
            allowLAN: resolvedAllowLAN,
            defaultUpstream: configuration.defaultUpstream,
            providerOverrides: configuration.providerOverrides
        )
        self.store = store
        self.router = UpstreamRouter(
            defaultUpstream: configuration.defaultUpstream,
            providerOverrides: configuration.providerOverrides,
            restrictCustomToPublicHTTPS: configuration.allowLAN
        )
        self.pipeline = TraceAnalysisPipeline(store: store, onTrace: onTrace)

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.urlCache = nil
        sessionConfig.httpCookieStorage = nil
        sessionConfig.httpShouldSetCookies = false
        sessionConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        sessionConfig.timeoutIntervalForRequest = 600
        sessionConfig.timeoutIntervalForResource = 1800
        sessionConfig.httpMaximumConnectionsPerHost = 64

        let opQueue = OperationQueue()
        opQueue.name = "prefixlens.proxy.urlsession"
        opQueue.maxConcurrentOperationCount = 16
        self.session = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: opQueue)
    }

    public var port: UInt16 {
        stateLock.withLock { $0.boundPort }
    }

    internal var activeConnectionCount: Int {
        stateLock.withLock { $0.activeConnections.count }
    }

    /// Starts the `NWListener` on the configured interface (loopback-only by default; `0.0.0.0` only when `allowLAN == true`)
    /// and returns the actual bound port.
    @discardableResult
    public func start() async throws -> UInt16 {
        let normalizedHost = configuration.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !configuration.allowLAN {
            guard ProxyConfiguration.isLoopbackHost(normalizedHost) else {
                throw ReverseProxyError.nonLoopbackHostNotAllowed(configuration.host)
            }
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let nwPort: NWEndpoint.Port = configuration.port == 0 ? .any : (NWEndpoint.Port(rawValue: configuration.port) ?? .any)
        if configuration.allowLAN && (normalizedHost == "0.0.0.0" || normalizedHost == "::") {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: .ipv4(.any),
                port: nwPort
            )
        } else {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: NWEndpoint.Host(configuration.host),
                port: nwPort
            )
        }

        let listener = try NWListener(using: params)
        stateLock.withLock {
            $0.listener = listener
            $0.isStopped = false
        }

        let startGuard = OSAllocatedUnfairLock(initialState: false)

        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] newState in
                guard let self else { return }
                switch newState {
                case .ready:
                    let actualPort = listener.port?.rawValue ?? self.configuration.port
                    self.stateLock.withLock { $0.boundPort = actualPort }
                    let alreadyResumed = startGuard.withLock { resumed in
                        if resumed { return true }
                        resumed = true
                        return false
                    }
                    if !alreadyResumed {
                        continuation.resume(returning: actualPort)
                    }
                case .failed(let err):
                    let alreadyResumed = startGuard.withLock { resumed in
                        if resumed { return true }
                        resumed = true
                        return false
                    }
                    if !alreadyResumed {
                        continuation.resume(throwing: err)
                    }
                case .cancelled:
                    let waiters = self.stateLock.withLock { state -> [@Sendable () -> Void] in
                        let w = state.cancelWaiters
                        state.cancelWaiters.removeAll()
                        return w
                    }
                    for waiter in waiters {
                        waiter()
                    }
                    let alreadyResumed = startGuard.withLock { resumed in
                        if resumed { return true }
                        resumed = true
                        return false
                    }
                    if !alreadyResumed {
                        continuation.resume(throwing: CancellationError())
                    }
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }

            listener.start(queue: self.listenerQueue)
        }
    }

    /// Waits for all in-flight asynchronous diff & SQLite trace writes to complete.
    public func waitUntilIdleTraces() async {
        await pipeline.waitUntilIdle()
    }

    /// Clears in-memory session prompt cache (e.g. after wiping the trace database).
    public func resetSessionCache() async {
        await pipeline.reset()
    }

    public func stop() {
        let (listener, connections) = stateLock.withLock { state -> (NWListener?, [NWConnection]) in
            state.isStopped = true
            let l = state.listener
            state.listener = nil
            let c = Array(state.activeConnections.values)
            state.activeConnections.removeAll()
            return (l, c)
        }
        listener?.cancel()
        for conn in connections {
            conn.cancel()
        }
        session.invalidateAndCancel()
    }

    /// Stops the proxy and waits for the `NWListener` to reach `.cancelled` (with a short safety timeout)
    /// so immediate restarts on the same port never race with socket teardown.
    public func stopAndWait() async {
        let hasActiveListener = stateLock.withLock { $0.listener != nil }
        guard hasActiveListener else {
            stop()
            return
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let resumeOnce: @Sendable () -> Void = {
                let shouldResume = resumed.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if shouldResume {
                    continuation.resume()
                }
            }

            let shouldResumeImmediately = self.stateLock.withLock { state -> Bool in
                if state.listener == nil { return true }
                state.cancelWaiters.append(resumeOnce)
                return false
            }

            if shouldResumeImmediately {
                resumeOnce()
                return
            }

            self.stop()

            self.listenerQueue.asyncAfter(deadline: .now() + .milliseconds(400)) {
                resumeOnce()
            }
        }
    }

    private struct ActiveConnectionTaskState {
        var isClosed = false
        var task: URLSessionDataTask?
    }

    private func accept(_ connection: NWConnection) {
        let connID = ObjectIdentifier(connection)
        let stopped = stateLock.withLock { state -> Bool in
            if state.isStopped { return true }
            state.activeConnections[connID] = connection
            return false
        }
        if stopped {
            connection.cancel()
            return
        }

        let connQueue = DispatchQueue(label: "prefixlens.proxy.conn.\(connID.hashValue)", qos: .userInteractive)
        let activeTaskBox = OSAllocatedUnfairLock<ActiveConnectionTaskState>(initialState: ActiveConnectionTaskState())
        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled:
                let task = activeTaskBox.withLock { box -> URLSessionDataTask? in
                    box.isClosed = true
                    let cur = box.task
                    box.task = nil
                    return cur
                }
                task?.cancel()
            default:
                break
            }
        }
        connection.start(queue: connQueue)

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else {
                connection.cancel()
                return
            }
            await self.handleConnection(connection, connID: connID, activeTaskBox: activeTaskBox)
        }
    }

    private func handleConnection(
        _ connection: NWConnection,
        connID: ObjectIdentifier,
        activeTaskBox: OSAllocatedUnfairLock<ActiveConnectionTaskState>
    ) async {
        defer {
            _ = stateLock.withLock { $0.activeConnections.removeValue(forKey: connID) }
            connection.cancel()
        }

        var parser = HTTPRequestParser()

        connectionLoop: while true {
            var parsedRequest: ParsedHTTPRequest?

            parseLoop: while true {
                switch parser.nextEvent() {
                case .complete(let req):
                    parsedRequest = req
                    break parseLoop
                case .expect100Continue:
                    await sendRaw(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), on: connection)
                case .payloadTooLarge(let errMsg):
                    let errBytes = StreamTaskState.makeJSONErrorResponse(status: 413, message: errMsg, closeConnection: true)
                    await sendRaw(errBytes, on: connection)
                    break connectionLoop
                case .invalid(let errMsg):
                    let errBytes = StreamTaskState.makeJSONErrorResponse(status: 400, message: errMsg, closeConnection: true)
                    await sendRaw(errBytes, on: connection)
                    break connectionLoop
                case .needMoreData:
                    guard let chunk = await receiveChunk(from: connection), !chunk.isEmpty else {
                        break connectionLoop
                    }
                    parser.append(chunk)
                }
            }

            guard let request = parsedRequest else { break connectionLoop }

            // DNS rebinding guard: in default loopback-only mode, reject non-loopback Host headers.
            if !configuration.allowLAN,
               let hostHeader = request.headers.firstValue(forCaseInsensitiveName: "host"),
               !Self.isLoopbackHostHeader(hostHeader)
            {
                let errData = StreamTaskState.makeJSONErrorResponse(
                    status: 403,
                    message: "Forbidden Host header '\(hostHeader)' in loopback-only mode.",
                    closeConnection: true
                )
                await sendRaw(errData, on: connection)
                break connectionLoop
            }

            if request.target == "/_prefixlens/health" {
                let payload = Data("{\"status\":\"ok\",\"port\":\(port)}\n".utf8)
                let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: \(request.shouldCloseAfterResponse ? "close" : "keep-alive")\r\n\r\n"
                var resp = Data(header.utf8)
                resp.append(payload)
                await sendRaw(resp, on: connection)
                if request.shouldCloseAfterResponse { break connectionLoop }
                continue
            }

            let shouldContinue = await forwardRequest(request, on: connection, activeTaskBox: activeTaskBox)
            if !shouldContinue || request.shouldCloseAfterResponse {
                break connectionLoop
            }
        }
    }

    private func forwardRequest(
        _ request: ParsedHTTPRequest,
        on connection: NWConnection,
        activeTaskBox: OSAllocatedUnfairLock<ActiveConnectionTaskState>
    ) async -> Bool {
        guard let route = router.resolve(target: request.target, headers: request.headers, body: request.body) else {
            let isBlockedCustom = request.target.hasPrefix("/custom/")
            let status = isBlockedCustom ? 403 : 404
            let msg = isBlockedCustom
                ? "Blocked /custom/ target '\(request.target)': cloud metadata/link-local addresses are always forbidden, and private/loopback or non-HTTPS targets are blocked in LAN mode."
                : "Unknown route '\(request.target)'. Expected /anthropic/*, /openai/*, /gemini/*, /openrouter/*, or /custom/<host>/*."
            let errData = StreamTaskState.makeJSONErrorResponse(status: status, message: msg, closeConnection: request.shouldCloseAfterResponse)
            await sendRaw(errData, on: connection)
            return !request.shouldCloseAfterResponse
        }

        var upstreamRequest = URLRequest(url: route.upstreamURL)
        upstreamRequest.httpMethod = request.method
        upstreamRequest.cachePolicy = .reloadIgnoringLocalCacheData
        upstreamRequest.timeoutInterval = 600
        if !request.body.isEmpty {
            upstreamRequest.httpBody = request.body
        }

        // Byte-for-byte header passthrough (filtering ONLY hop-by-hop headers).
        var seenHeaderKeys = Set<String>()
        for (name, value) in request.headers.forwardableUpstreamHeaders() {
            let lower = name.lowercased()
            if seenHeaderKeys.insert(lower).inserted {
                upstreamRequest.setValue(value, forHTTPHeaderField: name)
            } else {
                upstreamRequest.addValue(value, forHTTPHeaderField: name)
            }
        }

        let streamState = StreamTaskState(
            connection: connection,
            provider: route.provider,
            requestMethod: request.method,
            shouldCloseConnection: request.shouldCloseAfterResponse
        )

        let dataTask = session.dataTask(with: upstreamRequest)
        let alreadyClosed = activeTaskBox.withLock { box -> Bool in
            if box.isClosed { return true }
            box.task = dataTask
            return false
        }
        if alreadyClosed {
            dataTask.cancel()
            return false
        }
        delegate.register(taskIdentifier: dataTask.taskIdentifier, state: streamState)

        let requestTimestamp = Date()
        await pipeline.beginTracking()
        dataTask.resume()

        let outcome = await streamState.awaitOutcome()
        activeTaskBox.withLock { $0.task = nil }
        delegate.unregister(taskIdentifier: dataTask.taskIdentifier)

        await pipeline.record(
            provider: route.provider,
            method: request.method,
            sanitizedPath: route.sanitizedPath,
            requestHeaders: request.headers,
            requestBody: request.body,
            outcome: outcome,
            timestamp: requestTimestamp,
            alreadyTracked: true
        )

        // If upstream errored (either 502 with Connection: close or mid-stream truncation), close socket cleanly.
        if outcome.transportErrorDescription != nil {
            return false
        }
        return true
    }

    private static func isLoopbackHostHeader(_ rawHost: String) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty else { return true }
        if host.hasPrefix("[") {
            if let closeIdx = host.firstIndex(of: "]") {
                host = String(host[host.index(after: host.startIndex)..<closeIdx])
            }
        } else if let colonIdx = host.firstIndex(of: ":") {
            host = String(host[..<colonIdx])
        }
        return ProxyConfiguration.isLoopbackHost(host)
    }

    private func receiveChunk(from connection: NWConnection) async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if error != nil {
                    continuation.resume(returning: nil)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if isComplete {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func sendRaw(_ data: Data, on connection: NWConnection) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(content: data, completion: .contentProcessed { _ in
                continuation.resume()
            })
        }
    }
}
