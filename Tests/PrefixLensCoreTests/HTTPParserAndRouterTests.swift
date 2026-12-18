import Foundation
import Testing
@testable import PrefixLensCore

@Suite("HTTP Request Parser & Upstream Router")
struct HTTPParserAndRouterTests {

    @Test("Parses chunked request bodies, Expect: 100-continue, and pipelined keep-alive requests")
    func chunkedAndKeepAliveParsing() {
        var parser = HTTPRequestParser()
        let chunkedPayload = "POST /anthropic/v1/messages HTTP/1.1\r\nHost: 127.0.0.1:4141\r\nExpect: 100-continue\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nHello\r\n6\r\n World\r\n0\r\n\r\n"
        let nextGet = "GET /_prefixlens/health HTTP/1.1\r\nHost: 127.0.0.1:4141\r\nConnection: close\r\n\r\n"

        parser.append(Data((chunkedPayload + nextGet).utf8))

        // First yields 100-continue prompt
        if case .expect100Continue = parser.nextEvent() {
            // Expected
        } else {
            Issue.record("Expected 100-continue signal")
        }

        // Next yields complete decoded chunked POST
        if case .complete(let req1) = parser.nextEvent() {
            #expect(req1.method == "POST")
            #expect(req1.target == "/anthropic/v1/messages")
            #expect(String(decoding: req1.body, as: UTF8.self) == "Hello World")
            #expect(!req1.shouldCloseAfterResponse)
        } else {
            Issue.record("Expected completed chunked request")
        }

        // Next yields pipelined GET on same connection
        if case .complete(let req2) = parser.nextEvent() {
            #expect(req2.method == "GET")
            #expect(req2.target == "/_prefixlens/health")
            #expect(req2.shouldCloseAfterResponse)
        } else {
            Issue.record("Expected second pipelined request")
        }
    }

    @Test("UpstreamRouter maps all 4 provider prefixes, custom hosts, and --upstream overrides")
    func upstreamRoutingRules() {
        let router = UpstreamRouter()
        let emptyHdrs = RawHTTPHeaders()

        let r1 = router.resolve(target: "/anthropic/v1/messages", headers: emptyHdrs, body: Data())
        #expect(r1?.provider == .anthropic)
        #expect(r1?.upstreamURL.absoluteString == "https://api.anthropic.com/v1/messages")

        let r2 = router.resolve(target: "/openai/v1/chat/completions", headers: emptyHdrs, body: Data())
        #expect(r2?.provider == .openai)
        #expect(r2?.upstreamURL.absoluteString == "https://api.openai.com/v1/chat/completions")

        let r3 = router.resolve(target: "/gemini/v1beta/models/gemini-2.5-pro:generateContent", headers: emptyHdrs, body: Data())
        #expect(r3?.provider == .gemini)
        #expect(r3?.upstreamURL.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-pro:generateContent")

        let r4 = router.resolve(target: "/openrouter/v1/chat/completions", headers: emptyHdrs, body: Data())
        #expect(r4?.provider == .openrouter)
        #expect(r4?.upstreamURL.absoluteString == "https://openrouter.ai/api/v1/chat/completions")

        let r5 = router.resolve(target: "/custom/127.0.0.1:9090/v1/messages", headers: emptyHdrs, body: Data())
        #expect(r5?.provider == .anthropic)
        #expect(r5?.upstreamURL.absoluteString == "http://127.0.0.1:9090/v1/messages")

        let r6 = router.resolve(target: "/custom/api.example.org/v1/chat/completions", headers: emptyHdrs, body: Data())
        #expect(r6?.provider == .openai)
        #expect(r6?.upstreamURL.absoluteString == "https://api.example.org/v1/chat/completions")

        // Fallback with --upstream
        let overrideRouter = UpstreamRouter(defaultUpstream: URL(string: "http://127.0.0.1:8080")!)
        let r7 = overrideRouter.resolve(target: "/v1/messages", headers: RawHTTPHeaders([("x-api-key", "sk-ant-x")]), body: Data())
        #expect(r7?.provider == .anthropic)
        #expect(r7?.upstreamURL.absoluteString == "http://127.0.0.1:8080/v1/messages")
    }

    @Test("SSRF guard always blocks cloud metadata/link-local/0.0.0.0 and blocks loopback/RFC1918/HTTP in LAN mode")
    func ssrfCustomRouteGuard() {
        let loopbackRouter = UpstreamRouter(restrictCustomToPublicHTTPS: false)
        let lanRouter = UpstreamRouter(restrictCustomToPublicHTTPS: true)
        let emptyHdrs = RawHTTPHeaders()

        // Always blocked in BOTH loopback and LAN modes: IMDS, link-local, unspecified, userinfo spoofing
        let alwaysBlockedTargets = [
            "/custom/http/169.254.169.254/latest/meta-data/",
            "/custom/https/169.254.169.254/latest/meta-data/",
            "/custom/169.254.1.2/v1/messages",
            "/custom/http/[fe80::1]:8080/v1/messages",
            "/custom/http/0.0.0.0:4141/v1/messages",
            "/custom/http/[::]:4141/v1/messages",
            "/custom/http/[::ffff:169.254.169.254]/latest/meta-data/",
            "/custom/http/metadata.google.internal/computeMetadata/v1/",
            "/custom/https/api.openai.com@169.254.169.254/latest/meta-data/"
        ]
        for target in alwaysBlockedTargets {
            #expect(loopbackRouter.resolve(target: target, headers: emptyHdrs, body: Data()) == nil, "Loopback router must block \(target)")
            #expect(lanRouter.resolve(target: target, headers: emptyHdrs, body: Data()) == nil, "LAN router must block \(target)")
        }

        // In LAN mode (0.0.0.0), loopback, RFC1918, ULA, .local, and plaintext HTTP are all blocked
        let lanBlockedTargets = [
            "/custom/127.0.0.1:11434/api/chat",
            "/custom/http/127.0.0.1:11434/api/chat",
            "/custom/https/127.0.0.1:11434/api/chat",
            "/custom/https/localhost:8080/v1/messages",
            "/custom/https/[::1]:8080/v1/messages",
            "/custom/https/[::ffff:127.0.0.1]:8080/v1/messages",
            "/custom/https/10.0.0.5/v1/chat/completions",
            "/custom/https/172.16.0.1/v1/chat/completions",
            "/custom/https/192.168.1.10/v1/chat/completions",
            "/custom/https/[fc00::1]/v1/chat/completions",
            "/custom/https/my-mac.local/v1/chat/completions",
            "/custom/http/api.example.org/v1/chat/completions"
        ]
        for target in lanBlockedTargets {
            #expect(lanRouter.resolve(target: target, headers: emptyHdrs, body: Data()) == nil, "LAN router must block \(target)")
        }

        // Public HTTPS custom hosts remain allowed in LAN mode
        let allowed = lanRouter.resolve(target: "/custom/https/api.example.org/v1/chat/completions", headers: emptyHdrs, body: Data())
        #expect(allowed?.upstreamURL.absoluteString == "https://api.example.org/v1/chat/completions")
        let allowedImplicit = lanRouter.resolve(target: "/custom/api.example.org/v1/chat/completions", headers: emptyHdrs, body: Data())
        #expect(allowedImplicit?.upstreamURL.absoluteString == "https://api.example.org/v1/chat/completions")
    }

    @Test("HTTPRequestParser enforces hard max body cap on Content-Length and chunked transfer bodies")
    func requestBodySizeCap() {
        // 1. Default 64 MiB cap rejects oversized Content-Length immediately in O(1) without buffering body
        var defaultParser = HTTPRequestParser()
        let hugeCL = "POST /anthropic/v1/messages HTTP/1.1\r\nHost: 127.0.0.1:4141\r\nContent-Length: 104857600\r\n\r\n"
        defaultParser.append(Data(hugeCL.utf8))
        if case .payloadTooLarge = defaultParser.nextEvent() {
            // Expected
        } else {
            Issue.record("Expected .payloadTooLarge for 100 MB Content-Length")
        }

        // 2. Single chunk larger than maxBodyBytes rejected immediately
        var chunkParser1 = HTTPRequestParser(maxBodyBytes: 16)
        let hugeChunk = "POST /anthropic/v1/messages HTTP/1.1\r\nHost: 127.0.0.1:4141\r\nTransfer-Encoding: chunked\r\n\r\n20\r\n"
        chunkParser1.append(Data(hugeChunk.utf8))
        if case .payloadTooLarge = chunkParser1.nextEvent() {
            // Expected
        } else {
            Issue.record("Expected .payloadTooLarge for oversized single chunk")
        }

        // 3. Cumulative multi-chunk body exceeding maxBodyBytes rejected
        var chunkParser2 = HTTPRequestParser(maxBodyBytes: 10)
        let multiChunk = "POST /anthropic/v1/messages HTTP/1.1\r\nHost: 127.0.0.1:4141\r\nTransfer-Encoding: chunked\r\n\r\n6\r\n123456\r\n6\r\n789012\r\n0\r\n\r\n"
        chunkParser2.append(Data(multiChunk.utf8))
        if case .payloadTooLarge = chunkParser2.nextEvent() {
            // Expected
        } else {
            Issue.record("Expected .payloadTooLarge for cumulative chunked overflow")
        }
    }
}
