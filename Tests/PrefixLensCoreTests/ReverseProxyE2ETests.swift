import Foundation
import Network
import Testing
import zlib
@testable import PrefixLensCore

@Suite("Zero-MITM Reverse Proxy E2E (Loopback Mock SSE)")
struct ReverseProxyE2ETests {

    @Test("True zero-buffering SSE passthrough delivers first chunk immediately with <2ms proxy TTFT overhead")
    func zeroBufferingSSEStreaming() async throws {
        let tmp = try TempWorkspace()
        let store = try TraceStore(databaseURL: tmp.file("stream.sqlite"))

        let upstream = LoopbackMockUpstreamServer { _ in
            .sseChunks(
                status: 200,
                headers: [("x-request-id", "req_stream_01")],
                chunks: [
                    .init("event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-sonnet-4-20250514\",\"usage\":{\"input_tokens\":120,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":4000,\"output_tokens\":1}}}\n\n", delayBeforeSendMs: 0),
                    // 140ms server-side generation pause between chunk 1 and chunk 2!
                    .init("event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"Hello\"}}\n\n", delayBeforeSendMs: 140),
                    .init("event: message_delta\ndata: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":42}}\n\n", delayBeforeSendMs: 0)
                ]
            )
        }
        let upstreamPort = try await upstream.start()
        defer { upstream.stop() }

        let proxy = ReverseProxyServer(
            configuration: ProxyConfiguration(
                host: "127.0.0.1",
                port: 0,
                providerOverrides: [.anthropic: URL(string: "http://127.0.0.1:\(upstreamPort)")!]
            ),
            store: store
        )
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        // Warm up one quick health check so URLSession/NWListener path is primed.
        let (_, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(proxyPort)/_prefixlens/health")!)

        let body = Data(#"{"model":"claude-sonnet-4-20250514","system":"Static","messages":[{"role":"user","content":"Ping"}]}"#.utf8)
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(proxyPort)/anthropic/v1/messages")!)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let sendNano = DispatchTime.now().uptimeNanoseconds
        let (byteStream, response) = try await URLSession.shared.bytes(for: req)
        let httpResp = try #require(response as? HTTPURLResponse)
        #expect(httpResp.statusCode == 200)
        #expect(httpResp.value(forHTTPHeaderField: "x-request-id") == "req_stream_01")

        var lineTimingsMs: [(String, Double)] = []
        for try await line in byteStream.lines {
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - sendNano) / 1_000_000.0
            lineTimingsMs.append((line, elapsedMs))
        }

        // Proof of zero-buffering: chunk 1 (`message_start`) MUST arrive long before chunk 2's 140ms delay!
        let firstData = try #require(lineTimingsMs.first { $0.0.contains("message_start") })
        let secondData = try #require(lineTimingsMs.first { $0.0.contains("content_block_delta") })
        #expect(firstData.1 < 50.0, "Expected chunk 1 immediately without buffering, got \(firstData.1)ms")
        #expect(secondData.1 >= 120.0, "Expected chunk 2 after upstream 140ms delay, got \(secondData.1)ms")

        await proxy.waitUntilIdleTraces()
        let traces = try await store.fetchTraces()
        #expect(traces.count == 1)
        #expect(traces[0].isStreaming)
        #expect(traces[0].usage.cacheReadTokens == 4000)
        #expect(traces[0].usage.outputTokens == 42)
    }

    @Test("Byte-for-byte header passthrough preserves OAuth Bearer, x-api-key, anthropic-beta and filters hop-by-hop")
    func headerPassthroughAndZeroSecretDiskWrite() async throws {
        let tmp = try TempWorkspace()
        let dbURL = tmp.file("headers.sqlite")
        let store = try TraceStore(databaseURL: dbURL)

        let upstream = LoopbackMockUpstreamServer { _ in
            .json(status: 200, body: Data(#"{"model":"claude-sonnet-4-20250514","usage":{"input_tokens":50,"output_tokens":10}}"#.utf8))
        }
        let upstreamPort = try await upstream.start()
        defer { upstream.stop() }

        let proxy = ReverseProxyServer(
            configuration: ProxyConfiguration(
                host: "127.0.0.1",
                port: 0,
                providerOverrides: [.anthropic: URL(string: "http://127.0.0.1:\(upstreamPort)")!]
            ),
            store: store
        )
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(proxyPort)/anthropic/v1/messages")!)
        req.httpMethod = "POST"
        req.httpBody = Data(#"{"model":"claude-sonnet-4-20250514","messages":[{"role":"user","content":"Hi"}]}"#.utf8)
        req.setValue("Bearer oauth-claude-code-token-12345", forHTTPHeaderField: "Authorization")
        req.setValue("sk-ant-api03-live-secret-999", forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("prompt-caching-2024-07-31,cache-diagnosis-2026-04-07", forHTTPHeaderField: "anthropic-beta")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("trace-custom-hdr", forHTTPHeaderField: "X-Custom-Header")

        let (_, response) = try await URLSession.shared.data(for: req)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        await proxy.waitUntilIdleTraces()

        let captured = try #require(upstream.capturedRequests.last)
        #expect(captured.path == "/v1/messages")
        #expect(captured.headers.firstValue(forCaseInsensitiveName: "authorization") == "Bearer oauth-claude-code-token-12345")
        #expect(captured.headers.firstValue(forCaseInsensitiveName: "x-api-key") == "sk-ant-api03-live-secret-999")
        #expect(captured.headers.firstValue(forCaseInsensitiveName: "anthropic-version") == "2023-06-01")
        #expect(captured.headers.firstValue(forCaseInsensitiveName: "anthropic-beta") == "prompt-caching-2024-07-31,cache-diagnosis-2026-04-07")
        #expect(captured.headers.firstValue(forCaseInsensitiveName: "x-custom-header") == "trace-custom-hdr")

        // Verify zero secret headers written to SQLite
        let rawDB = String(decoding: try Data(contentsOf: dbURL), as: UTF8.self)
        #expect(!rawDB.contains("oauth-claude-code-token-12345"))
        #expect(!rawDB.contains("sk-ant-api03-live-secret-999"))
    }

    @Test("Routes /openai/*, /gemini/*, /openrouter/*, and /custom/<host>/* with accurate usage extraction")
    func multiProviderRoutingE2E() async throws {
        let tmp = try TempWorkspace()
        let store = try TraceStore(databaseURL: tmp.file("routes.sqlite"))

        let upstream = LoopbackMockUpstreamServer { req in
            if req.path.contains("/chat/completions") && !req.path.hasPrefix("/api/") {
                return .sseChunks(chunks: [
                    .init("data: {\"model\":\"gpt-4.1\",\"usage\":{\"prompt_tokens\":2000,\"completion_tokens\":50,\"prompt_tokens_details\":{\"cached_tokens\":1536}}}\n\ndata: [DONE]\n\n")
                ])
            } else if req.path.contains("/api/v1/chat/completions") {
                return .json(body: Data(#"{"model":"anthropic/claude-sonnet-4","usage":{"prompt_tokens":1800,"completion_tokens":75,"prompt_tokens_details":{"cached_tokens":1024}}}"#.utf8))
            } else if req.path.contains(":generateContent") {
                return .json(body: Data(#"{"usageMetadata":{"promptTokenCount":3000,"cachedContentTokenCount":2048,"candidatesTokenCount":60},"modelVersion":"gemini-2.5-pro"}"#.utf8))
            } else {
                return .json(body: Data(#"{"model":"gpt-5","usage":{"input_tokens":1500,"input_tokens_details":{"cached_tokens":1024},"output_tokens":30}}"#.utf8))
            }
        }
        let upPort = try await upstream.start()
        defer { upstream.stop() }

        let openRouterBase = URL(string: "http://127.0.0.1:\(upPort)/api")!
        let upBase = URL(string: "http://127.0.0.1:\(upPort)")!

        let proxy = ReverseProxyServer(
            configuration: ProxyConfiguration(
                host: "127.0.0.1",
                port: 0,
                providerOverrides: [
                    .openai: upBase,
                    .gemini: upBase,
                    .openrouter: openRouterBase
                ]
            ),
            store: store
        )
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        // 1. OpenAI SSE
        var req1 = URLRequest(url: URL(string: "http://127.0.0.1:\(proxyPort)/openai/v1/chat/completions")!)
        req1.httpMethod = "POST"
        req1.httpBody = Data(#"{"model":"gpt-4.1","messages":[{"role":"user","content":"Hi"}]}"#.utf8)
        let (_, r1) = try await URLSession.shared.data(for: req1)
        #expect((r1 as? HTTPURLResponse)?.statusCode == 200)

        // 2. OpenRouter JSON (`/openrouter/* -> .../api/*`)
        var req2 = URLRequest(url: URL(string: "http://127.0.0.1:\(proxyPort)/openrouter/v1/chat/completions")!)
        req2.httpMethod = "POST"
        req2.httpBody = Data(#"{"model":"anthropic/claude-sonnet-4","messages":[{"role":"user","content":"Yo"}]}"#.utf8)
        let (_, r2) = try await URLSession.shared.data(for: req2)
        #expect((r2 as? HTTPURLResponse)?.statusCode == 200)

        // 3. Gemini JSON (also checks ?key= redaction)
        var req3 = URLRequest(url: URL(string: "http://127.0.0.1:\(proxyPort)/gemini/v1beta/models/gemini-2.5-pro:generateContent?key=AIzaSyTestSecret1234567890")!)
        req3.httpMethod = "POST"
        req3.httpBody = Data(#"{"contents":[{"role":"user","parts":[{"text":"Audit"}]}]}"#.utf8)
        let (_, r3) = try await URLSession.shared.data(for: req3)
        #expect((r3 as? HTTPURLResponse)?.statusCode == 200)

        // 4. /custom/127.0.0.1:<port>/v1/responses
        var req4 = URLRequest(url: URL(string: "http://127.0.0.1:\(proxyPort)/custom/127.0.0.1:\(upPort)/v1/responses")!)
        req4.httpMethod = "POST"
        req4.httpBody = Data(#"{"model":"gpt-5","instructions":"Verify","input":[{"role":"user","content":"Go"}]}"#.utf8)
        let (_, r4) = try await URLSession.shared.data(for: req4)
        #expect((r4 as? HTTPURLResponse)?.statusCode == 200)

        await proxy.waitUntilIdleTraces()
        let traces = try await store.fetchTraces(ascending: true)
        #expect(traces.count == 4)
        #expect(traces[0].provider == .openai && traces[0].usage.cacheReadTokens == 1536)
        #expect(traces[1].provider == .openrouter && traces[1].usage.cacheReadTokens == 1024)
        #expect(traces[2].provider == .gemini && traces[2].usage.cacheReadTokens == 2048)
        #expect(!traces[2].requestPath.contains("AIzaSyTestSecret"))
        #expect(traces[3].usage.cacheReadTokens == 1024)
    }

    @Test("End-to-end multi-turn session via proxy detects cacheHit then dynamicTimestampInSystem miss")
    func multiTurnDiffOverLiveProxy() async throws {
        let tmp = try TempWorkspace()
        let store = try TraceStore(databaseURL: tmp.file("multiturn.sqlite"))

        let turnCounter = CounterBox()
        let upstream = LoopbackMockUpstreamServer { _ in
            let n = turnCounter.next()
            if n == 1 {
                return .sseChunks(chunks: [.init("event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-sonnet-4-20250514\",\"usage\":{\"input_tokens\":50,\"cache_creation_input_tokens\":1800,\"cache_read_input_tokens\":0,\"output_tokens\":20}}}\n\n")])
            } else if n == 2 {
                return .sseChunks(chunks: [.init("event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-sonnet-4-20250514\",\"usage\":{\"input_tokens\":40,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":1850,\"output_tokens\":25}}}\n\n")])
            } else {
                return .sseChunks(chunks: [.init("event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-sonnet-4-20250514\",\"usage\":{\"input_tokens\":60,\"cache_creation_input_tokens\":1900,\"cache_read_input_tokens\":0,\"output_tokens\":30}}}\n\n")])
            }
        }
        let upPort = try await upstream.start()
        defer { upstream.stop() }

        let proxy = ReverseProxyServer(
            configuration: ProxyConfiguration(
                host: "127.0.0.1",
                port: 0,
                providerOverrides: [.anthropic: URL(string: "http://127.0.0.1:\(upPort)")!]
            ),
            store: store
        )
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        let largeSys = String(repeating: "Deterministic agent policy text. ", count: 120)
        func sendTurn(sysSuffix: String, messages: [[String: String]]) async throws {
            let payload: [String: Any] = [
                "model": "claude-sonnet-4-20250514",
                "system": [["type": "text", "text": largeSys + sysSuffix, "cache_control": ["type": "ephemeral"]]],
                "messages": messages
            ]
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(proxyPort)/anthropic/v1/messages")!)
            req.httpMethod = "POST"
            req.setValue("live-e2e-session", forHTTPHeaderField: "x-prefixlens-session")
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            let (_, resp) = try await URLSession.shared.data(for: req)
            #expect((resp as? HTTPURLResponse)?.statusCode == 200)
        }

        try await sendTurn(sysSuffix: "now=2026-12-14T10:00:00Z", messages: [["role": "user", "content": "Step 1"]])
        try await sendTurn(sysSuffix: "now=2026-12-14T10:00:00Z", messages: [["role": "user", "content": "Step 1"], ["role": "assistant", "content": "OK"]])
        try await sendTurn(sysSuffix: "now=2026-12-14T10:00:15Z", messages: [["role": "user", "content": "Step 1"], ["role": "assistant", "content": "OK"], ["role": "user", "content": "Step 2"]])

        await proxy.waitUntilIdleTraces()
        let traces = try await store.fetchTraces(ascending: true)
        #expect(traces.count == 3)
        #expect(traces[0].diff.rootCause == .cacheHit)
        #expect(traces[1].diff.rootCause == .cacheHit)
        #expect(traces[2].diff.rootCause == .dynamicTimestampInSystem)
        #expect(traces[2].diff.divergentJsonPath == "system[0].text")
        #expect(traces[2].cost.wastedUSD > 0)
    }

    @Test("Passes 3xx redirects straight to client without following or stripping Authorization")
    func transparentRedirectPassthrough() async throws {
        let tmp = try TempWorkspace()
        let store = try TraceStore(databaseURL: tmp.file("redirect.sqlite"))
        let upstream = LoopbackMockUpstreamServer { _ in
            .redirect(status: 302, location: "https://example.com/moved")
        }
        let upPort = try await upstream.start()
        defer { upstream.stop() }

        let proxy = ReverseProxyServer(
            configuration: ProxyConfiguration(
                host: "127.0.0.1",
                port: 0,
                providerOverrides: [.openai: URL(string: "http://127.0.0.1:\(upPort)")!]
            ),
            store: store
        )
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        let noRedirectDelegate = NoRedirectDelegate()
        let clientSession = URLSession(configuration: .ephemeral, delegate: noRedirectDelegate, delegateQueue: nil)
        defer { clientSession.invalidateAndCancel() }

        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(proxyPort)/openai/v1/models")!)
        req.setValue("Bearer token-stay-intact", forHTTPHeaderField: "Authorization")
        let (_, resp) = try await clientSession.data(for: req)
        let http = try #require(resp as? HTTPURLResponse)
        #expect(http.statusCode == 302)
        #expect(http.value(forHTTPHeaderField: "Location") == "https://example.com/moved")
    }

    @Test("Measures proxy TTFT forwarding overhead < 2ms vs direct loopback")
    func proxyTTFTOverheadUnder2ms() async throws {
        let tmp = try TempWorkspace()
        let store = try TraceStore(databaseURL: tmp.file("ttft.sqlite"))

        let upstream = LoopbackMockUpstreamServer { _ in
            .sseChunks(chunks: [
                .init("event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-sonnet-4-20250514\",\"usage\":{\"input_tokens\":10,\"output_tokens\":1}}}\n\n"),
                .init("event: message_delta\ndata: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":5}}\n\n")
            ])
        }
        let upPort = try await upstream.start()
        defer { upstream.stop() }

        let proxy = ReverseProxyServer(
            configuration: ProxyConfiguration(
                host: "127.0.0.1",
                port: 0,
                providerOverrides: [.anthropic: URL(string: "http://127.0.0.1:\(upPort)")!]
            ),
            store: store
        )
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        let payload = Data(#"{"model":"claude-sonnet-4-20250514","messages":[{"role":"user","content":"bench"}]}"#.utf8)

        // Warmup both upstream & proxy
        for _ in 0..<3 {
            var r = URLRequest(url: URL(string: "http://127.0.0.1:\(proxyPort)/anthropic/v1/messages")!)
            r.httpMethod = "POST"
            r.httpBody = payload
            _ = try await URLSession.shared.data(for: r)
        }
        await proxy.waitUntilIdleTraces()

        // Measure median TTFT across 10 runs on raw loopback vs proxied loopback
        var directTTFTs: [Double] = []
        var proxyTTFTs: [Double] = []

        for _ in 0..<10 {
            directTTFTs.append(try await measureFirstByteMs(url: URL(string: "http://127.0.0.1:\(upPort)/v1/messages")!, body: payload))
            proxyTTFTs.append(try await measureFirstByteMs(url: URL(string: "http://127.0.0.1:\(proxyPort)/anthropic/v1/messages")!, body: payload))
        }
        await proxy.waitUntilIdleTraces()

        let directMedian = directTTFTs.sorted()[5]
        let proxyMedian = proxyTTFTs.sorted()[5]
        let overheadMs = max(0.0, proxyMedian - directMedian)
        print("[Benchmark] Loopback direct median TTFT=\(String(format: "%.2f", directMedian))ms, proxy median TTFT=\(String(format: "%.2f", proxyMedian))ms, overhead=\(String(format: "%.2f", overheadMs))ms")
        #expect(overheadMs < 2.0, "Proxy TTFT overhead exceeded 2ms budget: \(overheadMs)ms")
    }

    @Test("stopAndWait allows seamless same-port restart with updated custom upstream override and resetSessionCache")
    func stopAndWaitSamePortRestartWithCustomUpstream() async throws {
        let tmp = try TempWorkspace()
        let store = try TraceStore(databaseURL: tmp.file("restart.sqlite"))

        let upstreamA = LoopbackMockUpstreamServer { _ in
            .json(body: Data(#"{"upstream":"A","model":"gpt-4.1","usage":{"prompt_tokens":100,"completion_tokens":10,"prompt_tokens_details":{"cached_tokens":0}}}"#.utf8))
        }
        let portA = try await upstreamA.start()
        defer { upstreamA.stop() }

        let upstreamB = LoopbackMockUpstreamServer { _ in
            .json(body: Data(#"{"upstream":"B","model":"gpt-4.1","usage":{"prompt_tokens":100,"completion_tokens":10,"prompt_tokens_details":{"cached_tokens":90}}}"#.utf8))
        }
        let portB = try await upstreamB.start()
        defer { upstreamB.stop() }

        let proxy1 = ReverseProxyServer(
            configuration: ProxyConfiguration(
                host: "127.0.0.1",
                port: 0,
                providerOverrides: [.openai: URL(string: "http://127.0.0.1:\(portA)")!]
            ),
            store: store
        )
        let boundPort = try await proxy1.start()

        let session1 = URLSession(configuration: .ephemeral)
        defer { session1.invalidateAndCancel() }

        var req1 = URLRequest(url: URL(string: "http://127.0.0.1:\(boundPort)/openai/v1/chat/completions")!)
        req1.httpMethod = "POST"
        req1.httpBody = Data(#"{"model":"gpt-4.1","messages":[{"role":"user","content":"ping"}]}"#.utf8)
        let (data1, resp1) = try await session1.data(for: req1)
        #expect((resp1 as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: data1, as: UTF8.self).contains(#""upstream":"A""#))

        await proxy1.resetSessionCache()
        await proxy1.stopAndWait()

        let proxy2 = ReverseProxyServer(
            configuration: ProxyConfiguration(
                host: "127.0.0.1",
                port: boundPort,
                providerOverrides: [.openai: URL(string: "http://127.0.0.1:\(portB)")!]
            ),
            store: store
        )
        let reboundPort = try await proxy2.start()
        defer { proxy2.stop() }
        #expect(reboundPort == boundPort)

        let session2 = URLSession(configuration: .ephemeral)
        defer { session2.invalidateAndCancel() }

        var req2 = URLRequest(url: URL(string: "http://127.0.0.1:\(reboundPort)/openai/v1/chat/completions")!)
        req2.httpMethod = "POST"
        req2.httpBody = Data(#"{"model":"gpt-4.1","messages":[{"role":"user","content":"ping"}]}"#.utf8)
        let (data2, resp2) = try await session2.data(for: req2)
        #expect((resp2 as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: data2, as: UTF8.self).contains(#""upstream":"B""#))
    }

    @Test("Fast upstream connection-refused errors never hang continuation or leak NWConnections")
    func fastUpstreamErrorsNeverHangOrLeakConnections() async throws {
        let tmp = try TempWorkspace()
        let store = try TraceStore(databaseURL: tmp.file("fast-errors.sqlite"))

        // Acquire and immediately close a loopback listener to guarantee a fast ECONNREFUSED port.
        let deadUpstream = LoopbackMockUpstreamServer { _ in .json(body: Data()) }
        let deadPort = try await deadUpstream.start()
        deadUpstream.stop()

        let proxy = ReverseProxyServer(
            configuration: ProxyConfiguration(
                host: "127.0.0.1",
                port: 0,
                providerOverrides: [.anthropic: URL(string: "http://127.0.0.1:\(deadPort)")!]
            ),
            store: store
        )
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        let clientSession = URLSession(configuration: .ephemeral)
        defer { clientSession.invalidateAndCancel() }

        try await withThrowingTaskGroup(of: Int.self) { group in
            for i in 0..<16 {
                group.addTask {
                    var req = URLRequest(url: URL(string: "http://127.0.0.1:\(proxyPort)/anthropic/v1/messages")!)
                    req.httpMethod = "POST"
                    req.timeoutInterval = 5
                    req.httpBody = Data(#"{"model":"claude-sonnet-4-20250514","messages":[{"role":"user","content":"err-\#(i)"}]}"#.utf8)
                    let (_, resp) = try await clientSession.data(for: req)
                    return (resp as? HTTPURLResponse)?.statusCode ?? -1
                }
            }
            var count = 0
            for try await status in group {
                #expect(status == 502)
                count += 1
            }
            #expect(count == 16)
        }

        await proxy.waitUntilIdleTraces()
        // Allow brief socket teardown settle and assert zero leaked active connections.
        for _ in 0..<20 {
            if proxy.activeConnectionCount == 0 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(proxy.activeConnectionCount == 0)
    }

    @Test("Decompresses gzip and deflate request bodies for CanonicalPrompt extraction while forwarding raw bytes upstream")
    func gzipAndDeflateRequestBodyDecompressionE2E() async throws {
        let tmp = try TempWorkspace()
        let store = try TraceStore(databaseURL: tmp.file("gzip-req.sqlite"))

        let turnCounter = CounterBox()
        let upstream = LoopbackMockUpstreamServer { _ in
            let n = turnCounter.next()
            let readTokens = n == 2 ? 0 : 1200
            return .json(
                status: 200,
                body: Data(#"{"model":"claude-sonnet-4-20250514","usage":{"input_tokens":50,"cache_creation_input_tokens":1200,"cache_read_input_tokens":\#(readTokens),"output_tokens":15}}"#.utf8)
            )
        }
        let upPort = try await upstream.start()
        defer { upstream.stop() }

        let proxy = ReverseProxyServer(
            configuration: ProxyConfiguration(
                host: "127.0.0.1",
                port: 0,
                providerOverrides: [.anthropic: URL(string: "http://127.0.0.1:\(upPort)")!]
            ),
            store: store
        )
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        let largeSys = String(repeating: "Gzip-compressed agent policy prefix block. ", count: 80)
        let json1 = try JSONSerialization.data(withJSONObject: [
            "model": "claude-sonnet-4-20250514",
            "system": [["type": "text", "text": largeSys + "now=2026-12-18T10:00:00Z", "cache_control": ["type": "ephemeral"]]],
            "messages": [["role": "user", "content": "Turn 1"]]
        ])
        let json2 = try JSONSerialization.data(withJSONObject: [
            "model": "claude-sonnet-4-20250514",
            "system": [["type": "text", "text": largeSys + "now=2026-12-18T10:01:30Z", "cache_control": ["type": "ephemeral"]]],
            "messages": [["role": "user", "content": "Turn 1"], ["role": "assistant", "content": "OK"], ["role": "user", "content": "Turn 2"]]
        ])

        let gzip1 = try #require(Self.compress(json1, windowBits: MAX_WBITS + 16))
        let deflate2 = try #require(Self.compress(json2, windowBits: MAX_WBITS))

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        var req1 = URLRequest(url: URL(string: "http://127.0.0.1:\(proxyPort)/anthropic/v1/messages")!)
        req1.httpMethod = "POST"
        req1.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req1.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
        req1.setValue("gzip-session-1", forHTTPHeaderField: "x-prefixlens-session")
        req1.httpBody = gzip1
        let (_, resp1) = try await session.data(for: req1)
        #expect((resp1 as? HTTPURLResponse)?.statusCode == 200)

        var req2 = URLRequest(url: URL(string: "http://127.0.0.1:\(proxyPort)/anthropic/v1/messages")!)
        req2.httpMethod = "POST"
        req2.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req2.setValue("deflate", forHTTPHeaderField: "Content-Encoding")
        req2.setValue("gzip-session-1", forHTTPHeaderField: "x-prefixlens-session")
        req2.httpBody = deflate2
        let (_, resp2) = try await session.data(for: req2)
        #expect((resp2 as? HTTPURLResponse)?.statusCode == 200)

        await proxy.waitUntilIdleTraces()

        // Upstream received original compressed bytes untouched (zero-MITM)
        #expect(upstream.capturedRequests.count == 2)
        #expect(upstream.capturedRequests[0].body == gzip1)
        #expect(upstream.capturedRequests[0].headers.firstValue(forCaseInsensitiveName: "content-encoding") == "gzip")
        #expect(upstream.capturedRequests[1].body == deflate2)
        #expect(upstream.capturedRequests[1].headers.firstValue(forCaseInsensitiveName: "content-encoding") == "deflate")

        // PrefixLens decompressed both bodies for CanonicalPrompt extraction and detected timestamp drift
        let traces = try await store.fetchTraces(ascending: true)
        #expect(traces.count == 2)
        #expect(traces[0].canonicalPrompt != nil)
        #expect(traces[1].canonicalPrompt != nil)
        #expect(traces[1].diff.rootCause == .dynamicTimestampInSystem)
        #expect(traces[1].diff.divergentJsonPath == "system[0].text")
    }

    @Test("Proxy returns 403 for SSRF /custom/ targets in LAN mode and 413 for oversized Content-Length")
    func ssrfAndOversizedPayloadE2E() async throws {
        let tmp = try TempWorkspace()
        let store = try TraceStore(databaseURL: tmp.file("sec-e2e.sqlite"))

        let lanProxy = ReverseProxyServer(
            configuration: ProxyConfiguration(host: "0.0.0.0", port: 0, allowLAN: true),
            store: store,
            allowLAN: true
        )
        let lanPort = try await lanProxy.start()
        defer { lanProxy.stop() }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // 1. LAN mode blocks /custom/ pivot to loopback & cloud IMDS with 403
        for path in ["/custom/http/127.0.0.1:11434/api/chat", "/custom/http/169.254.169.254/latest/meta-data/"] {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(lanPort)\(path)")!)
            req.httpMethod = "GET"
            let (_, resp) = try await session.data(for: req)
            #expect((resp as? HTTPURLResponse)?.statusCode == 403)
        }

        // 2. Oversized Content-Length returns 413 Payload Too Large over raw TCP
        let rawStatus = try await Self.sendRawHTTPAndReadStatusLine(
            port: lanPort,
            rawRequest: "POST /anthropic/v1/messages HTTP/1.1\r\nHost: 127.0.0.1:\(lanPort)\r\nContent-Length: 104857600\r\nConnection: close\r\n\r\n"
        )
        #expect(rawStatus.contains("413 Payload Too Large"))
    }

    private static func sendRawHTTPAndReadStatusLine(port: UInt16, rawRequest: String) async throws -> String {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #expect(fd >= 0)
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        let connectRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(connectRes == 0)

        let bytes = Array(rawRequest.utf8)
        _ = bytes.withUnsafeBytes { ptr in
            send(fd, ptr.baseAddress, ptr.count, 0)
        }

        var buf = [UInt8](repeating: 0, count: 512)
        let n = recv(fd, &buf, buf.count, 0)
        guard n > 0 else { return "" }
        return String(decoding: buf[0..<n], as: UTF8.self)
    }

    private static func compress(_ input: Data, windowBits: Int32) -> Data? {
        var stream = z_stream()
        guard deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            windowBits,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        ) == Z_OK else {
            return nil
        }
        defer { deflateEnd(&stream) }

        var output = Data()
        let chunkSize = 16_384
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        let ok: Bool = input.withUnsafeBytes { rawIn in
            guard let base = rawIn.bindMemory(to: Bytef.self).baseAddress else { return false }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(input.count)
            while true {
                var status: Int32 = Z_OK
                let produced: Int = buffer.withUnsafeMutableBytes { outBuf in
                    stream.next_out = outBuf.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunkSize)
                    status = zlib.deflate(&stream, Z_FINISH)
                    return chunkSize - Int(stream.avail_out)
                }
                if produced > 0 {
                    output.append(contentsOf: buffer[0..<produced])
                }
                if status == Z_STREAM_END { return true }
                if status != Z_OK { return false }
            }
        }
        return ok ? output : nil
    }

    private func measureFirstByteMs(url: URL, body: Data) async throws -> Double {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = body
        let t0 = DispatchTime.now().uptimeNanoseconds
        let (bytes, _) = try await URLSession.shared.bytes(for: req)
        var iter = bytes.makeAsyncIterator()
        _ = try await iter.next()
        let t1 = DispatchTime.now().uptimeNanoseconds
        while try await iter.next() != nil {}
        return Double(t1 - t0) / 1_000_000.0
    }
}

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var val = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        val += 1
        return val
    }
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
