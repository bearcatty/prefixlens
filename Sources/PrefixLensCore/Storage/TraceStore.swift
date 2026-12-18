import Foundation
import SQLite3

public enum TraceStoreError: Error, LocalizedError, Sendable {
    case openFailed(String)
    case prepareFailed(String)
    case stepFailed(String)
    case encodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "SQLite open failed: \(msg)"
        case .prepareFailed(let msg): return "SQLite prepare failed: \(msg)"
        case .stepFailed(let msg): return "SQLite step failed: \(msg)"
        case .encodingFailed(let msg): return "JSON encoding failed: \(msg)"
        }
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private final class SQLiteConnectionBox: @unchecked Sendable {
    var handle: OpaquePointer?
    init(_ handle: OpaquePointer?) {
        self.handle = handle
    }
    deinit {
        if let handle {
            sqlite3_close_v2(handle)
        }
    }
}

/// Actor-isolated local SQLite WAL persistence layer using native `libsqlite3` (0 third-party dependencies).
/// Guarantees zero API keys or Authorization headers ever reach disk.
public actor TraceStore {
    public let databaseURL: URL
    private let connectionBox: SQLiteConnectionBox
    private var db: OpaquePointer? { connectionBox.handle }

    private static let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        return enc
    }()

    private static let decoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }()

    public static var defaultDatabaseURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".prefixlens", isDirectory: true)
            .appendingPathComponent("traces.sqlite", isDirectory: false)
    }

    public init(databaseURL: URL = TraceStore.defaultDatabaseURL) throws {
        self.databaseURL = databaseURL
        let parentDir = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Unknown SQLite error (\(rc))"
            if let handle { sqlite3_close_v2(handle) }
            throw TraceStoreError.openFailed(msg)
        }
        self.connectionBox = SQLiteConnectionBox(handle)

        try Self.executeSQL(handle, """
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        PRAGMA busy_timeout=5000;
        PRAGMA foreign_keys=ON;

        CREATE TABLE IF NOT EXISTS traces (
            id TEXT PRIMARY KEY,
            timestamp REAL NOT NULL,
            provider TEXT NOT NULL,
            model TEXT NOT NULL,
            session_key TEXT NOT NULL,
            http_method TEXT NOT NULL,
            request_path TEXT NOT NULL,
            status_code INTEGER NOT NULL,
            is_streaming INTEGER NOT NULL,
            ttft_ms REAL,
            latency_ms REAL NOT NULL,
            raw_input_tokens INTEGER NOT NULL,
            uncached_input_tokens INTEGER NOT NULL,
            cache_creation_tokens INTEGER NOT NULL,
            cache_read_tokens INTEGER NOT NULL,
            output_tokens INTEGER NOT NULL,
            total_prompt_tokens INTEGER NOT NULL,
            actual_usd REAL NOT NULL,
            saved_usd REAL NOT NULL,
            wasted_usd REAL NOT NULL,
            uncached_baseline_usd REAL NOT NULL,
            root_cause TEXT NOT NULL,
            first_divergent_byte_offset INTEGER,
            divergent_json_path TEXT,
            before_snippet TEXT,
            after_snippet TEXT,
            shared_prefix_bytes INTEGER NOT NULL,
            previous_bytes_count INTEGER NOT NULL,
            current_bytes_count INTEGER NOT NULL,
            expected_cacheable_tokens INTEGER NOT NULL,
            fix_suggestion TEXT NOT NULL,
            canonical_prompt_json BLOB,
            sanitized_headers_json TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_traces_session_time
            ON traces(provider, session_key, timestamp DESC);
        CREATE INDEX IF NOT EXISTS idx_traces_model_session_time
            ON traces(provider, model, session_key, timestamp DESC);
        CREATE INDEX IF NOT EXISTS idx_traces_timestamp
            ON traces(timestamp DESC);
        CREATE INDEX IF NOT EXISTS idx_traces_root_cause
            ON traces(root_cause);
        """)
    }

    /// Queries the current SQLite journal mode (verifies `wal`).
    public func journalMode() throws -> String {
        guard let db else { throw TraceStoreError.openFailed("Database closed") }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "PRAGMA journal_mode;", -1, &stmt, nil) == SQLITE_OK else {
            throw TraceStoreError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        guard sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) else {
            throw TraceStoreError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
        return String(cString: ptr)
    }

    /// Saves a trace record while strictly scrubbing secret headers and secret URL params.
    public func insert(_ trace: TraceRecord) throws {
        try insertBatch([trace])
    }

    /// Saves multiple trace records atomically within a single WAL transaction.
    public func insertBatch(_ traces: [TraceRecord]) throws {
        guard let db else { throw TraceStoreError.openFailed("Database closed") }
        guard !traces.isEmpty else { return }

        let sql = """
        INSERT OR REPLACE INTO traces (
            id, timestamp, provider, model, session_key, http_method, request_path,
            status_code, is_streaming, ttft_ms, latency_ms,
            raw_input_tokens, uncached_input_tokens, cache_creation_tokens, cache_read_tokens,
            output_tokens, total_prompt_tokens,
            actual_usd, saved_usd, wasted_usd, uncached_baseline_usd,
            root_cause, first_divergent_byte_offset, divergent_json_path,
            before_snippet, after_snippet, shared_prefix_bytes, previous_bytes_count,
            current_bytes_count, expected_cacheable_tokens, fix_suggestion,
            canonical_prompt_json, sanitized_headers_json
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """

        if traces.count > 1 {
            try Self.executeSQL(db, "BEGIN IMMEDIATE TRANSACTION;")
        }

        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            if traces.count > 1 { try? Self.executeSQL(db, "ROLLBACK;") }
            throw TraceStoreError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }

        do {
            for rawTrace in traces {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)

                // Unconditionally scrub all API keys, Bearer tokens, x-api-key, JWTs, and query secrets
                // from headers, path, snippets, and prompt body before writing a single byte to SQLite.
                let trace = PIIRedactor.redactSecretsInTrace(rawTrace)
                let safePath = PIIRedactor.sanitizeRequestPath(trace.requestPath)
                let safeHeaders = PIIRedactor.sanitizeHeaders(trace.sanitizedHeaders)
                let safeHeadersData = try Self.encoder.encode(safeHeaders)
                let safeHeadersStr = String(decoding: safeHeadersData, as: UTF8.self)
                let promptData: Data? = try trace.canonicalPrompt.map { try Self.encoder.encode($0) }

                bindText(stmt, 1, trace.id.uuidString)
                sqlite3_bind_double(stmt, 2, trace.timestamp.timeIntervalSince1970)
                bindText(stmt, 3, trace.provider.rawValue)
                bindText(stmt, 4, trace.model)
                bindText(stmt, 5, trace.sessionKey)
                bindText(stmt, 6, trace.httpMethod)
                bindText(stmt, 7, safePath)
                sqlite3_bind_int(stmt, 8, Int32(trace.statusCode))
                sqlite3_bind_int(stmt, 9, trace.isStreaming ? 1 : 0)
                if let ttft = trace.ttftMs {
                    sqlite3_bind_double(stmt, 10, ttft)
                } else {
                    sqlite3_bind_null(stmt, 10)
                }
                sqlite3_bind_double(stmt, 11, trace.latencyMs)

                sqlite3_bind_int64(stmt, 12, Int64(trace.usage.rawInputTokens))
                sqlite3_bind_int64(stmt, 13, Int64(trace.usage.uncachedInputTokens))
                sqlite3_bind_int64(stmt, 14, Int64(trace.usage.cacheCreationTokens))
                sqlite3_bind_int64(stmt, 15, Int64(trace.usage.cacheReadTokens))
                sqlite3_bind_int64(stmt, 16, Int64(trace.usage.outputTokens))
                sqlite3_bind_int64(stmt, 17, Int64(trace.usage.totalPromptTokens))

                sqlite3_bind_double(stmt, 18, trace.cost.actualUSD)
                sqlite3_bind_double(stmt, 19, trace.cost.savedUSD)
                sqlite3_bind_double(stmt, 20, trace.cost.wastedUSD)
                sqlite3_bind_double(stmt, 21, trace.cost.uncachedBaselineUSD)

                bindText(stmt, 22, trace.diff.rootCause.rawValue)
                if let divOffset = trace.diff.firstDivergentByteOffset {
                    sqlite3_bind_int64(stmt, 23, Int64(divOffset))
                } else {
                    sqlite3_bind_null(stmt, 23)
                }
                bindOptionalText(stmt, 24, trace.diff.divergentJsonPath)
                bindOptionalText(stmt, 25, trace.diff.beforeSnippet)
                bindOptionalText(stmt, 26, trace.diff.afterSnippet)
                sqlite3_bind_int64(stmt, 27, Int64(trace.diff.sharedPrefixBytes))
                sqlite3_bind_int64(stmt, 28, Int64(trace.diff.previousBytesCount))
                sqlite3_bind_int64(stmt, 29, Int64(trace.diff.currentBytesCount))
                sqlite3_bind_int64(stmt, 30, Int64(trace.diff.expectedCacheableTokens))
                bindText(stmt, 31, trace.diff.fixSuggestion)

                if let promptData, !promptData.isEmpty {
                    _ = promptData.withUnsafeBytes { raw in
                        sqlite3_bind_blob(stmt, 32, raw.baseAddress, Int32(promptData.count), sqliteTransient)
                    }
                } else {
                    sqlite3_bind_null(stmt, 32)
                }
                bindText(stmt, 33, safeHeadersStr)

                let stepRc = sqlite3_step(stmt)
                guard stepRc == SQLITE_DONE else {
                    throw TraceStoreError.stepFailed(String(cString: sqlite3_errmsg(db)))
                }
            }
            if traces.count > 1 {
                try Self.executeSQL(db, "COMMIT;")
            }
        } catch {
            if traces.count > 1 {
                try? Self.executeSQL(db, "ROLLBACK;")
            }
            throw error
        }
    }

    /// Finds the most recent `CanonicalPrompt` matching `(provider, model, sessionKey)`,
    /// falling back to `(provider, sessionKey)` when the model changed mid-session.
    public func previousPrompt(
        provider: ProviderKind,
        model: String,
        sessionKey: String
    ) throws -> CanonicalPrompt? {
        guard let db else { throw TraceStoreError.openFailed("Database closed") }

        // First look up exact (provider, model, sessionKey) match.
        let exactSQL = """
        SELECT canonical_prompt_json, timestamp FROM traces
        WHERE provider = ? AND model = ? AND session_key = ? AND canonical_prompt_json IS NOT NULL
        ORDER BY timestamp DESC LIMIT 1;
        """
        if let exact = try queryPrompt(db: db, sql: exactSQL, bindings: [provider.rawValue, model, sessionKey]) {
            // Check if a different model had an even newer turn in the same session (model switch back-and-forth).
            let sessionSQL = """
            SELECT canonical_prompt_json, timestamp FROM traces
            WHERE provider = ? AND session_key = ? AND canonical_prompt_json IS NOT NULL
            ORDER BY timestamp DESC LIMIT 1;
            """
            if let latestInSession = try queryPrompt(db: db, sql: sessionSQL, bindings: [provider.rawValue, sessionKey]),
               latestInSession.timestamp > exact.timestamp
            {
                return latestInSession.prompt
            }
            return exact.prompt
        }

        // Fallback to (provider, sessionKey) to detect model switches within the same session.
        let fallbackSQL = """
        SELECT canonical_prompt_json, timestamp FROM traces
        WHERE provider = ? AND session_key = ? AND canonical_prompt_json IS NOT NULL
        ORDER BY timestamp DESC LIMIT 1;
        """
        return try queryPrompt(db: db, sql: fallbackSQL, bindings: [provider.rawValue, sessionKey])?.prompt
    }

    /// Fetches traces ordered chronologically (ascending by default for replay/CI analysis, or descending for live feeds).
    public func fetchTraces(limit: Int? = nil, ascending: Bool = true) throws -> [TraceRecord] {
        guard let db else { throw TraceStoreError.openFailed("Database closed") }
        let order = ascending ? "ASC" : "DESC"
        let limitClause = limit.map { " LIMIT \($0)" } ?? ""
        let sql = """
        SELECT
            id, timestamp, provider, model, session_key, http_method, request_path,
            status_code, is_streaming, ttft_ms, latency_ms,
            raw_input_tokens, cache_creation_tokens, cache_read_tokens, output_tokens,
            actual_usd, saved_usd, wasted_usd, uncached_baseline_usd,
            root_cause, first_divergent_byte_offset, divergent_json_path,
            before_snippet, after_snippet, shared_prefix_bytes, previous_bytes_count,
            current_bytes_count, expected_cacheable_tokens, fix_suggestion,
            canonical_prompt_json, sanitized_headers_json
        FROM traces
        ORDER BY timestamp \(order)\(limitClause);
        """

        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw TraceStoreError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }

        var results: [TraceRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let record = decodeRow(stmt) {
                results.append(record)
            }
        }
        return results
    }

    public func count() throws -> Int {
        guard let db else { throw TraceStoreError.openFailed("Database closed") }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM traces;", -1, &stmt, nil) == SQLITE_OK else {
            throw TraceStoreError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return 0
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    public func deleteAll() throws {
        guard let db else { throw TraceStoreError.openFailed("Database closed") }
        try Self.executeSQL(db, "DELETE FROM traces;")
    }

    /// Exports a PII-redacted `.prefixlens.json` diagnostic bundle to disk.
    public func exportRedactedBundle(to outputURL: URL) throws -> DiagnosticBundle {
        let traces = try fetchTraces(ascending: true)
        let bundle = PIIRedactor.exportBundle(from: traces)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(bundle)
        try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: outputURL, options: .atomic)
        return bundle
    }

    // MARK: - SQLite Helpers

    private func queryPrompt(
        db: OpaquePointer,
        sql: String,
        bindings: [String]
    ) throws -> (prompt: CanonicalPrompt, timestamp: Date)? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw TraceStoreError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        for (idx, val) in bindings.enumerated() {
            bindText(stmt, Int32(idx + 1), val)
        }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        guard let blob = sqlite3_column_blob(stmt, 0) else { return nil }
        let len = Int(sqlite3_column_bytes(stmt, 0))
        let data = Data(bytes: blob, count: len)
        let ts = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
        guard let prompt = try? Self.decoder.decode(CanonicalPrompt.self, from: data) else {
            return nil
        }
        return (prompt, ts)
    }

    private func decodeRow(_ stmt: OpaquePointer?) -> TraceRecord? {
        guard let stmt else { return nil }
        let idStr = colText(stmt, 0) ?? UUID().uuidString
        let id = UUID(uuidString: idStr) ?? UUID()
        let timestamp = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
        let provider = ProviderKind(rawValue: colText(stmt, 2) ?? "custom") ?? .custom
        let model = colText(stmt, 3) ?? "unknown"
        let sessionKey = colText(stmt, 4) ?? "default"
        let httpMethod = colText(stmt, 5) ?? "POST"
        let requestPath = colText(stmt, 6) ?? "/"
        let statusCode = Int(sqlite3_column_int(stmt, 7))
        let isStreaming = sqlite3_column_int(stmt, 8) != 0
        let ttftMs: Double? = sqlite3_column_type(stmt, 9) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 9)
        let latencyMs = sqlite3_column_double(stmt, 10)

        let rawIn = Int(sqlite3_column_int64(stmt, 11))
        let cacheCreate = Int(sqlite3_column_int64(stmt, 12))
        let cacheRead = Int(sqlite3_column_int64(stmt, 13))
        let output = Int(sqlite3_column_int64(stmt, 14))
        let usage = TokenUsage(
            provider: provider,
            rawInputTokens: rawIn,
            cacheCreationTokens: cacheCreate,
            cacheReadTokens: cacheRead,
            outputTokens: output
        )

        let actualUSD = sqlite3_column_double(stmt, 15)
        let savedUSD = sqlite3_column_double(stmt, 16)
        let wastedUSD = sqlite3_column_double(stmt, 17)
        let uncachedUSD = sqlite3_column_double(stmt, 18)
        let pricing = CostCalculator.pricing(for: model, provider: provider)
        let cost = CostBreakdown(
            pricing: pricing,
            actualUSD: actualUSD,
            savedUSD: savedUSD,
            wastedUSD: wastedUSD,
            uncachedBaselineUSD: uncachedUSD
        )

        let rootCause = RootCause(rawValue: colText(stmt, 19) ?? "") ?? .cacheHit
        let divOffset: Int? = sqlite3_column_type(stmt, 20) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 20))
        let divPath = colText(stmt, 21)
        let beforeSnippet = colText(stmt, 22)
        let afterSnippet = colText(stmt, 23)
        let sharedBytes = Int(sqlite3_column_int64(stmt, 24))
        let prevBytes = Int(sqlite3_column_int64(stmt, 25))
        let currBytes = Int(sqlite3_column_int64(stmt, 26))
        let expectedTokens = Int(sqlite3_column_int64(stmt, 27))
        let fixSuggestion = colText(stmt, 28) ?? ""

        let diff = PrefixDiffResult(
            rootCause: rootCause,
            firstDivergentByteOffset: divOffset,
            divergentJsonPath: divPath,
            beforeSnippet: beforeSnippet,
            afterSnippet: afterSnippet,
            sharedPrefixBytes: sharedBytes,
            previousBytesCount: prevBytes,
            currentBytesCount: currBytes,
            expectedCacheableTokens: expectedTokens,
            fixSuggestion: fixSuggestion
        )

        var canonicalPrompt: CanonicalPrompt?
        if let blob = sqlite3_column_blob(stmt, 29) {
            let len = Int(sqlite3_column_bytes(stmt, 29))
            let data = Data(bytes: blob, count: len)
            canonicalPrompt = try? Self.decoder.decode(CanonicalPrompt.self, from: data)
        }

        var sanitizedHeaders: [String: String] = [:]
        if let headersStr = colText(stmt, 30), let headersData = headersStr.data(using: .utf8) {
            sanitizedHeaders = (try? Self.decoder.decode([String: String].self, from: headersData)) ?? [:]
        }

        return TraceRecord(
            id: id,
            timestamp: timestamp,
            provider: provider,
            model: model,
            sessionKey: sessionKey,
            httpMethod: httpMethod,
            requestPath: requestPath,
            statusCode: statusCode,
            isStreaming: isStreaming,
            ttftMs: ttftMs,
            latencyMs: latencyMs,
            usage: usage,
            cost: cost,
            diff: diff,
            canonicalPrompt: canonicalPrompt,
            sanitizedHeaders: sanitizedHeaders
        )
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        _ = value.withCString { cStr in
            sqlite3_bind_text(stmt, index, cStr, -1, sqliteTransient)
        }
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value {
            bindText(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func colText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, index)
        else { return nil }
        return String(cString: ptr)
    }

    private static func executeSQL(_ db: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "SQLite error \(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw TraceStoreError.stepFailed(msg)
        }
    }
}
