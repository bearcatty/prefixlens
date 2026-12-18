import Foundation
import Network
import os
@testable import PrefixLensCore

final class TempWorkspace: @unchecked Sendable {
    let url: URL

    init(name: String = UUID().uuidString) throws {
        self.url = FileManager.default.temporaryDirectory
            .appendingPathComponent("prefixlens-tests-\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func file(_ name: String) -> URL {
        url.appendingPathComponent(name)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

/// Recorded inbound HTTP request captured by the loopback mock upstream server.
struct MockCapturedRequest: Sendable {
    let method: String
    let path: String
    let headers: RawHTTPHeaders
    let body: Data
}

/// Real TCP loopback HTTP/1.1 mock upstream supporting delayed SSE chunk streaming for zero-buffering verification.
final class LoopbackMockUpstreamServer: @unchecked Sendable {
    struct ChunkedEvent: Sendable {
        let data: Data
        let delayBeforeSendMs: UInt64

        init(_ string: String, delayBeforeSendMs: UInt64 = 0) {
            self.data = Data(string.utf8)
            self.delayBeforeSendMs = delayBeforeSendMs
        }
    }

    enum PlannedResponse: Sendable {
        case sseChunks(status: Int = 200, headers: [(String, String)] = [], chunks: [ChunkedEvent])
        case json(status: Int = 200, headers: [(String, String)] = [], body: Data)
        case redirect(status: Int = 302, location: String)
    }

    private let queue = DispatchQueue(label: "prefixlens.test.mockupstream", qos: .userInteractive)
    private var listener: NWListener?
    private let lock = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var port: UInt16 = 0
        var captured: [MockCapturedRequest] = []
        var handler: (@Sendable (MockCapturedRequest) -> PlannedResponse)?
    }

    init(handler: @escaping @Sendable (MockCapturedRequest) -> PlannedResponse) {
        self.lock.withLock { $0.handler = handler }
    }

    func setHandler(_ handler: @escaping @Sendable (MockCapturedRequest) -> PlannedResponse) {
        lock.withLock { $0.handler = handler }
    }

    var capturedRequests: [MockCapturedRequest] {
        lock.withLock { $0.captured }
    }

    func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener

        let once = OSAllocatedUnfairLock(initialState: false)
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let p = listener.port?.rawValue ?? 0
                    self.lock.withLock { $0.port = p }
                    let done = once.withLock { v in let old = v; v = true; return old }
                    if !done { continuation.resume(returning: p) }
                case .failed(let err):
                    let done = once.withLock { v in let old = v; v = true; return old }
                    if !done { continuation.resume(throwing: err) }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        Task.detached { [weak self] in
            guard let self else { conn.cancel(); return }
            defer { conn.cancel() }

            var parser = HTTPRequestParser()
            while true {
                var parsed: ParsedHTTPRequest?
                loop: while true {
                    switch parser.nextEvent() {
                    case .complete(let req):
                        parsed = req
                        break loop
                    case .expect100Continue:
                        await self.send(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), on: conn)
                    case .invalid, .payloadTooLarge:
                        return
                    case .needMoreData:
                        guard let chunk = await self.receive(on: conn), !chunk.isEmpty else { return }
                        parser.append(chunk)
                    }
                }

                guard let req = parsed else { return }
                let captured = MockCapturedRequest(
                    method: req.method,
                    path: req.target,
                    headers: req.headers,
                    body: req.body
                )
                let handler = self.lock.withLock { state -> (@Sendable (MockCapturedRequest) -> PlannedResponse)? in
                    state.captured.append(captured)
                    return state.handler
                }
                let plan = handler?(captured) ?? .json(status: 200, body: Data("{}".utf8))

                switch plan {
                case .json(let status, let extraHeaders, let body):
                    var hdr = "HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n"
                    for (k, v) in extraHeaders { hdr += "\(k): \(v)\r\n" }
                    hdr += "Connection: \(req.shouldCloseAfterResponse ? "close" : "keep-alive")\r\n\r\n"
                    var pkt = Data(hdr.utf8)
                    pkt.append(body)
                    await self.send(pkt, on: conn)

                case .redirect(let status, let location):
                    let hdr = "HTTP/1.1 \(status) Found\r\nLocation: \(location)\r\nContent-Length: 0\r\nConnection: \(req.shouldCloseAfterResponse ? "close" : "keep-alive")\r\n\r\n"
                    await self.send(Data(hdr.utf8), on: conn)

                case .sseChunks(let status, let extraHeaders, let chunks):
                    var hdr = "HTTP/1.1 \(status) OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-cache\r\nTransfer-Encoding: chunked\r\n"
                    for (k, v) in extraHeaders { hdr += "\(k): \(v)\r\n" }
                    hdr += "Connection: \(req.shouldCloseAfterResponse ? "close" : "keep-alive")\r\n\r\n"
                    await self.send(Data(hdr.utf8), on: conn)

                    for chunk in chunks {
                        if chunk.delayBeforeSendMs > 0 {
                            try? await Task.sleep(nanoseconds: chunk.delayBeforeSendMs * 1_000_000)
                        }
                        let prefix = Data("\(String(chunk.data.count, radix: 16))\r\n".utf8)
                        var frame = Data()
                        frame.append(prefix)
                        frame.append(chunk.data)
                        frame.append(contentsOf: [0x0D, 0x0A])
                        await self.send(frame, on: conn)
                    }
                    await self.send(Data("0\r\n\r\n".utf8), on: conn)
                }

                if req.shouldCloseAfterResponse { return }
            }
        }
    }

    private func receive(on conn: NWConnection) async -> Data? {
        await withCheckedContinuation { cont in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if error != nil { cont.resume(returning: nil) }
                else if let data, !data.isEmpty { cont.resume(returning: data) }
                else if isComplete { cont.resume(returning: nil) }
                else { cont.resume(returning: nil) }
            }
        }
    }

    private func send(_ data: Data, on conn: NWConnection) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            conn.send(content: data, completion: .contentProcessed { _ in
                cont.resume()
            })
        }
    }
}
