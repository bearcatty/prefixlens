import Foundation
import PrefixLensCore

enum CLIError: Error, LocalizedError {
    case invalidArguments(String)

    var errorDescription: String? {
        switch self {
        case .invalidArguments(let msg): return msg
        }
    }
}

enum CLICommands {
    static let version = "1.1.0"

    static func run(arguments: [String]) async -> Int32 {
        let args = Array(arguments.dropFirst())
        guard let subcommand = args.first else {
            printUsage()
            return 0
        }

        if subcommand == "--help" || subcommand == "-h" || subcommand == "help" {
            printUsage()
            return 0
        }
        if subcommand == "--version" || subcommand == "-v" {
            print("prefixlens \(version)")
            return 0
        }

        let rest = Array(args.dropFirst())
        do {
            switch subcommand {
            case "proxy":
                return try await runProxy(args: rest)
            case "replay":
                return try await runReplay(args: rest)
            case "ci-check":
                return try await runCICheck(args: rest)
            case "demo":
                return try await runDemo(args: rest)
            case "export":
                return try await runExport(args: rest)
            case "stats":
                return try await runStats(args: rest)
            default:
                fputs("Error: unknown subcommand '\(subcommand)'. Run 'prefixlens --help'.\n", stderr)
                return 2
            }
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            return 2
        }
    }

    // MARK: - Subcommands

    private static func runProxy(args: [String]) async throws -> Int32 {
        var port: UInt16 = 4141
        var host = "127.0.0.1"
        var dbURL = TraceStore.defaultDatabaseURL
        var upstreamURL: URL?
        var noColor = false

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--port":
                let val = try nextValue(args, index: &i, flag: "--port")
                guard let parsed = UInt16(val) else {
                    throw CLIError.invalidArguments("Invalid port: \(val)")
                }
                port = parsed
            case "--host":
                host = try nextValue(args, index: &i, flag: "--host")
            case "--db":
                dbURL = URL(fileURLWithPath: try nextValue(args, index: &i, flag: "--db"))
            case "--upstream":
                let raw = try nextValue(args, index: &i, flag: "--upstream")
                guard let url = URL(string: raw) else {
                    throw CLIError.invalidArguments("Invalid upstream URL: \(raw)")
                }
                upstreamURL = url
            case "--no-color":
                noColor = true
            case "--help", "-h":
                print("Usage: prefixlens proxy [--port 4141] [--host 127.0.0.1] [--db <sqlite>] [--upstream <url>] [--no-color]")
                return 0
            default:
                throw CLIError.invalidArguments("Unknown option for proxy: \(arg)")
            }
            i += 1
        }

        let store = try TraceStore(databaseURL: dbURL)
        let formatter = TerminalFormatter(noColorFlag: noColor)
        let server = ReverseProxyServer(
            configuration: ProxyConfiguration(host: host, port: port, defaultUpstream: upstreamURL),
            store: store,
            onTrace: { trace in
                print(formatter.formatLiveTrace(trace))
                fflush(stdout)
            }
        )

        let boundPort = try await server.start()
        print(formatter.formatProxyBanner(host: host, port: boundPort, dbPath: dbURL.path, upstream: upstreamURL))
        fflush(stdout)

        await waitForTerminationSignal()
        server.stop()
        return 0
    }

    private static func runReplay(args: [String]) async throws -> Int32 {
        var inputPath: String?
        var asJSON = false
        var noColor = false
        var multiplier: Double?

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--json":
                asJSON = true
            case "--no-color":
                noColor = true
            case "--monthly-multiplier":
                let val = try nextValue(args, index: &i, flag: "--monthly-multiplier")
                guard let num = Double(val), num > 0 else {
                    throw CLIError.invalidArguments("Invalid --monthly-multiplier: \(val)")
                }
                multiplier = num
            case "--help", "-h":
                print("Usage: prefixlens replay <file.jsonl|sqlite> [--monthly-multiplier N] [--json] [--no-color]")
                return 0
            default:
                if arg.hasPrefix("-") {
                    throw CLIError.invalidArguments("Unknown option for replay: \(arg)")
                }
                inputPath = arg
            }
            i += 1
        }

        guard let inputPath else {
            throw CLIError.invalidArguments("Missing trace file argument. Usage: prefixlens replay <file.jsonl|sqlite>")
        }

        let traces = try await TraceLoader.load(from: URL(fileURLWithPath: inputPath))
        let report = ShadowReplayEngine.simulate(
            traces: traces,
            options: ShadowReplayOptions(monthlyMultiplier: multiplier)
        )

        if asJSON {
            try printJSON(report)
        } else {
            let formatter = TerminalFormatter(noColorFlag: noColor)
            print(formatter.formatReplayReport(report))
        }
        return 0
    }

    private static func runCICheck(args: [String]) async throws -> Int32 {
        var inputPath: String?
        var minHitRate: Double = 0.85
        var maxWastedUSD: Double = 0.50
        var asJSON = false
        var noColor = false

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--min-hit-rate":
                let val = try nextValue(args, index: &i, flag: "--min-hit-rate")
                guard let num = Double(val), num >= 0.0, num <= 1.0 else {
                    throw CLIError.invalidArguments("--min-hit-rate must be between 0.0 and 1.0")
                }
                minHitRate = num
            case "--max-wasted-usd":
                let val = try nextValue(args, index: &i, flag: "--max-wasted-usd")
                guard let num = Double(val), num >= 0.0 else {
                    throw CLIError.invalidArguments("--max-wasted-usd must be >= 0.0")
                }
                maxWastedUSD = num
            case "--json":
                asJSON = true
            case "--no-color":
                noColor = true
            case "--help", "-h":
                print("Usage: prefixlens ci-check <file.jsonl|sqlite> [--min-hit-rate 0.85] [--max-wasted-usd 0.50] [--json] [--no-color]")
                return 0
            default:
                if arg.hasPrefix("-") {
                    throw CLIError.invalidArguments("Unknown option for ci-check: \(arg)")
                }
                inputPath = arg
            }
            i += 1
        }

        guard let inputPath else {
            throw CLIError.invalidArguments("Missing trace file argument. Usage: prefixlens ci-check <file.jsonl|sqlite> --min-hit-rate 0.85 --max-wasted-usd 0.50")
        }

        let traces = try await TraceLoader.load(from: URL(fileURLWithPath: inputPath))
        let report = CIGateEvaluator.evaluate(
            traces: traces,
            minHitRate: minHitRate,
            maxWastedUSD: maxWastedUSD
        )

        if asJSON {
            try printJSON(report)
        } else {
            let formatter = TerminalFormatter(noColorFlag: noColor)
            print(formatter.formatCIGateReport(report))
        }
        return report.passed ? 0 : 1
    }

    private static func runDemo(args: [String]) async throws -> Int32 {
        var dbURL = TraceStore.defaultDatabaseURL
        var reset = false
        var noColor = false

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--db":
                dbURL = URL(fileURLWithPath: try nextValue(args, index: &i, flag: "--db"))
            case "--reset":
                reset = true
            case "--no-color":
                noColor = true
            case "--help", "-h":
                print("Usage: prefixlens demo [--db ~/.prefixlens/traces.sqlite] [--reset] [--no-color]")
                return 0
            default:
                throw CLIError.invalidArguments("Unknown option for demo: \(arg)")
            }
            i += 1
        }

        let traces = try await DemoGenerator.populateDemoDatabase(at: dbURL, reset: reset)
        let summary = TraceSummary(traces: traces)
        let formatter = TerminalFormatter(noColorFlag: noColor)
        print(formatter.paint("Generated \(traces.count)-turn multi-provider demo dataset", .bold, .green))
        print("Database:    \(dbURL.path)")
        print(String(format: "Hit Rate:    %.1f%%", summary.overallHitRate * 100.0))
        print(String(format: "Actual Cost: $%.4f | Saved: $%.4f | Wasted: $%.4f", summary.totalActualUSD, summary.totalSavedUSD, summary.totalWastedUSD))
        print("Root Causes: \(summary.rootCauseCounts.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: ", "))")
        return 0
    }

    private static func runExport(args: [String]) async throws -> Int32 {
        var inputPath: String?
        var outPath: String?

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--out", "-o":
                outPath = try nextValue(args, index: &i, flag: arg)
            case "--help", "-h":
                print("Usage: prefixlens export <sqlite> [--out bundle.prefixlens.json]")
                return 0
            default:
                if arg.hasPrefix("-") {
                    throw CLIError.invalidArguments("Unknown option for export: \(arg)")
                }
                inputPath = arg
            }
            i += 1
        }

        let dbURL = inputPath.map { URL(fileURLWithPath: $0) } ?? TraceStore.defaultDatabaseURL
        let outURL = URL(fileURLWithPath: outPath ?? "diagnostic.prefixlens.json")
        let store = try TraceStore(databaseURL: dbURL)
        let bundle = try await store.exportRedactedBundle(to: outURL)
        print("Exported \(bundle.traces.count) PII-redacted traces to \(outURL.path)")
        return 0
    }

    private static func runStats(args: [String]) async throws -> Int32 {
        var inputPath: String?
        var asJSON = false
        var noColor = false

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--json":
                asJSON = true
            case "--no-color":
                noColor = true
            case "--help", "-h":
                print("Usage: prefixlens stats [sqlite|jsonl] [--json] [--no-color]")
                return 0
            default:
                if arg.hasPrefix("-") {
                    throw CLIError.invalidArguments("Unknown option for stats: \(arg)")
                }
                inputPath = arg
            }
            i += 1
        }

        let url = inputPath.map { URL(fileURLWithPath: $0) } ?? TraceStore.defaultDatabaseURL
        let traces = try await TraceLoader.load(from: url)
        let summary = TraceSummary(traces: traces)

        if asJSON {
            try printJSON(summary)
        } else {
            let formatter = TerminalFormatter(noColorFlag: noColor)
            print(formatter.paint("PrefixLens Trace Summary", .bold, .cyan))
            print("Requests: \(summary.totalRequests) | Prompt Tokens: \(summary.totalPromptTokens) | Cached Read: \(summary.totalCacheReadTokens)")
            print(String(format: "Hit Rate: %.1f%% | Actual: $%.4f | Saved: $%.4f | Wasted: $%.4f", summary.overallHitRate * 100.0, summary.totalActualUSD, summary.totalSavedUSD, summary.totalWastedUSD))
        }
        return 0
    }

    // MARK: - Helpers

    private static func nextValue(_ args: [String], index: inout Int, flag: String) throws -> String {
        guard index + 1 < args.count else {
            throw CLIError.invalidArguments("Missing value for \(flag)")
        }
        index += 1
        return args[index]
    }

    private static func printJSON<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        print(String(decoding: data, as: UTF8.self))
    }

    private static func waitForTerminationSignal() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            signal(SIGINT, SIG_IGN)
            signal(SIGTERM, SIG_IGN)

            let queue = DispatchQueue(label: "prefixlens.cli.signals")
            let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: queue)
            let sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
            let resumed = ManagedSignalResumeBox(continuation: continuation, sources: [sigint, sigterm])

            sigint.setEventHandler { resumed.fire() }
            sigterm.setEventHandler { resumed.fire() }
            sigint.resume()
            sigterm.resume()
        }
    }

    private static func printUsage() {
        print("""
        prefixlens \(version) — Zero-MITM Prompt Cache Debugger, Shadow Replay & CI Gate (MIT)

        USAGE:
          prefixlens <subcommand> [options]

        SUBCOMMANDS:
          proxy      Start zero-MITM localhost HTTP reverse proxy (default 127.0.0.1:4141)
          replay     Simulate deterministic fixes on captured SQLite/JSONL sessions
          ci-check   Enforce cache hit-rate & wasted-USD thresholds (exits 1 on violation)
          demo       Generate realistic 18-turn multi-provider demo dataset in SQLite
          export     Export PII-redacted .prefixlens.json diagnostic bundle
          stats      Summarize trace database metrics

        EXAMPLES:
          prefixlens proxy --port 4141
          prefixlens demo --reset
          prefixlens replay ~/.prefixlens/traces.sqlite
          prefixlens ci-check ~/.prefixlens/traces.sqlite --min-hit-rate 0.85 --max-wasted-usd 0.50
        """)
    }
}

private final class ManagedSignalResumeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private let sources: [DispatchSourceSignal]

    init(continuation: CheckedContinuation<Void, Never>, sources: [DispatchSourceSignal]) {
        self.continuation = continuation
        self.sources = sources
    }

    func fire() {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        for src in sources {
            src.cancel()
        }
        cont?.resume()
    }
}
