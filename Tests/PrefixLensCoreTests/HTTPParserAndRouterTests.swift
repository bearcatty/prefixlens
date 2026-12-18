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
}
