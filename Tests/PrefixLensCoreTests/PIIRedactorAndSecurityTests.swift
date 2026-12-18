import Foundation
import Testing
@testable import PrefixLensCore

@Suite("PII Redactor & Zero-Key Storage Security")
struct PIIRedactorAndSecurityTests {

    @Test("Redacts emails, Bearer, Anthropic/OpenAI/Google keys, JWTs, and phones while preserving ISO dates")
    func redactAllPIIPatterns() {
        let raw = """
        Contact alice.smith@acme-corp.io or +1-415-555-0199.
        Auth: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c
        Keys: sk-ant-api03-secretvalue123456 sk-proj-openaisecret987654321 AIzaSyDummyKeyValue1234567890abcd
        Safe date: 2026-12-14T13:43:42Z UUID: 550e8400-e29b-41d4-a716-446655440000
        """
        let redacted = PIIRedactor.redact(raw)

        #expect(!redacted.contains("alice.smith@acme-corp.io"))
        #expect(!redacted.contains("415-555-0199"))
        #expect(!redacted.contains("SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"))
        #expect(!redacted.contains("sk-ant-api03"))
        #expect(!redacted.contains("sk-proj-openaisecret"))
        #expect(!redacted.contains("AIzaSyDummyKeyValue"))

        // ISO dates and UUIDs remain intact for cache diff debugging
        #expect(redacted.contains("2026-12-14T13:43:42Z"))
        #expect(redacted.contains("550e8400-e29b-41d4-a716-446655440000"))
    }

    @Test("SanitizeRequestPath scrubs API key query parameters")
    func sanitizeQueryParams() {
        let raw = "/gemini/v1beta/models/gemini-2.5-pro:generateContent?key=AIzaSySuperSecretKey123456&alt=sse"
        let clean = PIIRedactor.sanitizeRequestPath(raw)
        #expect(!clean.contains("AIzaSySuperSecretKey123456"))
        #expect(clean.contains("key=[REDACTED]"))
        #expect(clean.contains("alt=sse"))
    }

    @Test("TraceStore never persists Authorization, x-api-key, or x-goog-api-key headers to SQLite on disk")
    func zeroSecretPersistenceInSQLite() async throws {
        let tmp = try TempWorkspace()
        let dbURL = tmp.file("security.sqlite")
        let store = try TraceStore(databaseURL: dbURL)

        let secretBearer = "Bearer oauth-super-secret-token-999111"
        let secretAnthropic = "sk-ant-api03-never-save-me-123456"
        let secretGemini = "AIzaSyNeverSaveMe1234567890abcdef"

        let trace = TraceRecord(
            provider: .anthropic,
            model: "claude-sonnet-4-20250514",
            sessionKey: "sec-test",
            requestPath: "/anthropic/v1/messages?key=\(secretGemini)",
            statusCode: 200,
            isStreaming: true,
            latencyMs: 50,
            usage: TokenUsage(provider: .anthropic, rawInputTokens: 100, outputTokens: 20),
            cost: CostCalculator.calculate(usage: TokenUsage(provider: .anthropic, rawInputTokens: 100), model: "claude-sonnet-4", rootCause: .cacheHit),
            diff: PrefixDiffResult(rootCause: .cacheHit, fixSuggestion: "ok"),
            sanitizedHeaders: [
                "Authorization": secretBearer,
                "x-api-key": secretAnthropic,
                "x-goog-api-key": secretGemini,
                "anthropic-version": "2023-06-01"
            ]
        )
        try await store.insert(trace)

        let rows = try await store.fetchTraces()
        #expect(rows.count == 1)
        #expect(rows[0].sanitizedHeaders["anthropic-version"] == "2023-06-01")
        #expect(rows[0].sanitizedHeaders["authorization"] == nil)
        #expect(rows[0].sanitizedHeaders["Authorization"] == nil)
        #expect(rows[0].sanitizedHeaders["x-api-key"] == nil)
        #expect(rows[0].sanitizedHeaders["x-goog-api-key"] == nil)

        // Inspect raw SQLite file + WAL bytes directly on disk
        let dbBytes = try Data(contentsOf: dbURL)
        let walBytes = (try? Data(contentsOf: URL(fileURLWithPath: dbURL.path + "-wal"))) ?? Data()
        let combined = String(decoding: dbBytes + walBytes, as: UTF8.self)
        #expect(!combined.contains("oauth-super-secret-token-999111"))
        #expect(!combined.contains("never-save-me"))
        #expect(!combined.contains("AIzaSyNeverSaveMe"))
    }

    @Test("Exporting .prefixlens.json bundle scrubs all PII from prompt bodies and snippets")
    func bundleExportRedaction() async throws {
        let tmp = try TempWorkspace()
        let dbURL = tmp.file("export.sqlite")
        let bundleURL = tmp.file("diag.prefixlens.json")
        let store = try TraceStore(databaseURL: dbURL)

        let body = try JSONSerialization.data(withJSONObject: [
            "model": "gpt-4.1",
            "messages": [
                ["role": "system", "content": "Owner email: founder@startup.dev"],
                ["role": "user", "content": "Token is sk-proj-leaktest1234567890"]
            ]
        ])
        let prompt = try #require(CanonicalPromptExtractor.extract(provider: .openai, requestPath: "/openai/v1/chat/completions", body: body))
        let trace = TraceRecord(
            provider: .openai,
            model: "gpt-4.1",
            sessionKey: "s1",
            requestPath: "/openai/v1/chat/completions",
            statusCode: 200,
            isStreaming: false,
            latencyMs: 30,
            usage: TokenUsage(provider: .openai, rawInputTokens: 100),
            cost: CostCalculator.calculate(usage: TokenUsage(provider: .openai, rawInputTokens: 100), model: "gpt-4.1", rootCause: .cacheHit),
            diff: PrefixDiffResult(rootCause: .cacheHit, beforeSnippet: "founder@startup.dev", fixSuggestion: "ok"),
            canonicalPrompt: prompt
        )
        try await store.insert(trace)

        let bundle = try await store.exportRedactedBundle(to: bundleURL)
        #expect(bundle.traces.count == 1)

        let exportedString = try String(contentsOf: bundleURL, encoding: .utf8)
        #expect(!exportedString.contains("founder@startup.dev"))
        #expect(!exportedString.contains("sk-proj-leaktest1234567890"))
        #expect(exportedString.contains("[REDACTED_EMAIL]"))
        #expect(exportedString.contains("[REDACTED_API_KEY]"))
    }

    @Test("TraceStore scrubs sk-ant-, sk-, Bearer, and x-api-key embedded inside prompt bodies and snippets before SQLite write")
    func zeroSecretInPromptBodySQLiteAndExport() async throws {
        let tmp = try TempWorkspace()
        let dbURL = tmp.file("body-secrets.sqlite")
        let bundleURL = tmp.file("body-secrets.prefixlens.json")
        let store = try TraceStore(databaseURL: dbURL)

        let anthropicKey = "sk-ant-api03-body-secret-9988776655"
        let openAIKey = "sk-proj-openai-body-secret-1122334455"
        let bearerToken = "eyJbodyBearerSecretToken99887766"
        let inlineHeaderKey = "raw-x-api-key-secret-value-445566"

        let body = try JSONSerialization.data(withJSONObject: [
            "model": "claude-sonnet-4-20250514",
            "system": "Debug curl: -H 'Authorization: Bearer \(bearerToken)' -H 'x-api-key: \(inlineHeaderKey)'",
            "messages": [
                ["role": "user", "content": "Keys: \(anthropicKey) and \(openAIKey)"]
            ]
        ])
        let prompt = try #require(CanonicalPromptExtractor.extract(
            provider: .anthropic,
            requestPath: "/anthropic/v1/messages",
            body: body
        ))
        let trace = TraceRecord(
            provider: .anthropic,
            model: "claude-sonnet-4-20250514",
            sessionKey: "session-with-\(anthropicKey)",
            requestPath: "/anthropic/v1/messages",
            statusCode: 200,
            isStreaming: true,
            latencyMs: 42,
            usage: TokenUsage(provider: .anthropic, rawInputTokens: 120),
            cost: CostCalculator.calculate(usage: TokenUsage(provider: .anthropic, rawInputTokens: 120), model: "claude-sonnet-4", rootCause: .dynamicTimestampInSystem),
            diff: PrefixDiffResult(
                rootCause: .dynamicTimestampInSystem,
                beforeSnippet: "Authorization: Bearer \(bearerToken)",
                afterSnippet: "x-api-key: \(inlineHeaderKey) \(openAIKey)",
                fixSuggestion: "Remove \(anthropicKey)"
            ),
            canonicalPrompt: prompt,
            sanitizedHeaders: [
                "Authorization": "Bearer \(bearerToken)",
                "x-api-key": anthropicKey,
                "anthropic-version": "2023-06-01"
            ]
        )
        try await store.insert(trace)

        // Inspect raw SQLite + WAL bytes directly on disk
        let dbBytes = try Data(contentsOf: dbURL)
        let walBytes = (try? Data(contentsOf: URL(fileURLWithPath: dbURL.path + "-wal"))) ?? Data()
        let rawDisk = String(decoding: dbBytes + walBytes, as: UTF8.self)
        for secret in [anthropicKey, openAIKey, bearerToken, inlineHeaderKey] {
            #expect(!rawDisk.contains(secret), "Raw SQLite/WAL leaked secret: \(secret)")
        }

        // Also inspect decoded canonicalBytes from SQLite (since canonicalBytes is base64-encoded inside JSON BLOB)
        let rows = try await store.fetchTraces()
        #expect(rows.count == 1)
        let decodedCanonical = String(decoding: rows[0].canonicalPrompt?.canonicalBytes ?? Data(), as: UTF8.self)
        for secret in [anthropicKey, openAIKey, bearerToken, inlineHeaderKey] {
            #expect(!decodedCanonical.contains(secret), "Decoded canonicalBytes leaked secret: \(secret)")
        }

        // Inspect exported .prefixlens.json
        _ = try await store.exportRedactedBundle(to: bundleURL)
        let exported = try String(contentsOf: bundleURL, encoding: .utf8)
        for secret in [anthropicKey, openAIKey, bearerToken, inlineHeaderKey] {
            #expect(!exported.contains(secret), "Exported bundle leaked secret: \(secret)")
        }
    }

    @Test("ReverseProxyServer refuses non-loopback host binding (0.0.0.0) by default")
    func rejectsNonLoopbackBindHost() async throws {
        let tmp = try TempWorkspace()
        let store = try TraceStore(databaseURL: tmp.file("loopback-guard.sqlite"))
        let server = ReverseProxyServer(
            configuration: ProxyConfiguration(host: "0.0.0.0", port: 0),
            store: store
        )

        #expect(!server.configuration.allowLAN)
        do {
            _ = try await server.start()
            Issue.record("Expected ReverseProxyServer.start() to reject 0.0.0.0 when allowLAN is false")
        } catch let err as ReverseProxyError {
            #expect(err == .nonLoopbackHostNotAllowed("0.0.0.0"))
        }
    }

    @Test("ReverseProxyServer permits 0.0.0.0 binding only when allowLAN is explicitly true")
    func permitsNonLoopbackBindHostWhenAllowLANEnabled() async throws {
        let tmp = try TempWorkspace()
        let store = try TraceStore(databaseURL: tmp.file("lan-optin.sqlite"))

        // 1. Explicit allowLAN: true via ProxyConfiguration
        let server1 = ReverseProxyServer(
            configuration: ProxyConfiguration(host: "0.0.0.0", port: 0, allowLAN: true),
            store: store
        )
        #expect(server1.configuration.allowLAN)
        #expect(server1.configuration.host == "0.0.0.0")
        let port1 = try await server1.start()
        defer { server1.stop() }
        #expect(port1 > 0)

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (_, resp1) = try await session.data(from: URL(string: "http://127.0.0.1:\(port1)/_prefixlens/health")!)
        #expect((resp1 as? HTTPURLResponse)?.statusCode == 200)
        await server1.stopAndWait()

        // 2. Explicit allowLAN: true via ReverseProxyServer initializer promotes default loopback to 0.0.0.0
        let server2 = ReverseProxyServer(
            configuration: ProxyConfiguration(port: 0),
            store: store,
            allowLAN: true
        )
        #expect(server2.configuration.allowLAN)
        #expect(server2.configuration.host == "0.0.0.0")
        let port2 = try await server2.start()
        defer { server2.stop() }
        let (_, resp2) = try await session.data(from: URL(string: "http://127.0.0.1:\(port2)/_prefixlens/health")!)
        #expect((resp2 as? HTTPURLResponse)?.statusCode == 200)

        // 3. LAN IP detector never returns loopback or link-local addresses
        for ip in ProxyConfiguration.detectLocalLANIPAddresses() {
            #expect(!ip.hasPrefix("127."))
            #expect(!ip.hasPrefix("169.254."))
        }
    }
}
