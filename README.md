# PrefixLens CLI & Core (`prefixlens`)

Open-core MIT prompt cache debugger, canonical byte-level prefix diff engine, 2026 LLM cost ledger, offline Shadow Replay simulator, and CI cache-hit-rate gate built in **Swift 6** with **zero third-party dependencies**.

Looking for the native macOS SwiftUI desktop app with live visual diff inspection, timeline graphs, and menu-bar monitoring? Visit **[prefixlens.com](https://prefixlens.com)** or install via Homebrew Cask:

```bash
brew install --cask bearcatty/tap/prefixlens
```

## Install the CLI

### Homebrew (macOS 14+)

```bash
brew install bearcatty/tap/prefixlens
```

### Build from Source (Swift 6.0+, macOS 14+)

```bash
git clone https://github.com/bearcatty/prefixlens.git
cd prefixlens
swift build -c release
cp .build/release/prefixlens /usr/local/bin/prefixlens
```

## Quick Start

```bash
# 1. Start the zero-MITM localhost reverse proxy (no root certs required)
prefixlens proxy --port 4141

# 2. Point your SDK or agent at the local proxy
export ANTHROPIC_BASE_URL=http://127.0.0.1:4141/anthropic
export OPENAI_BASE_URL=http://127.0.0.1:4141/openai/v1
export GEMINI_API_BASE_URL=http://127.0.0.1:4141/gemini

# Or generate a realistic 18-turn multi-provider demo dataset right away
prefixlens demo --reset

# 3. Inspect cache hit rates and cost breakdown
prefixlens stats ~/.prefixlens/traces.sqlite

# 4. Run offline Shadow Replay to simulate deterministic fixes
prefixlens replay ~/.prefixlens/traces.sqlite

# 5. Gate CI pipelines on cache hit rate & wasted USD (exits 1 on violation)
prefixlens ci-check ~/.prefixlens/traces.sqlite --min-hit-rate 0.85 --max-wasted-usd 0.50

# 6. Export a PII- and secret-redacted diagnostic bundle
prefixlens export ~/.prefixlens/traces.sqlite --out diagnostic.prefixlens.json
```

## What's Included

- **`PrefixLensCore`** (MIT SwiftPM library):
  - **Zero-MITM Reverse Proxy (`ReverseProxyServer`)**: `Network.framework` (`NWListener`) + `URLSessionDataDelegate` bound to `127.0.0.1:4141` by default. Supports `/anthropic/*`, `/openai/*`, `/gemini/*`, `/openrouter/*`, `/custom/<host>/*`, and `--upstream <url>`. Zero-buffering chunked SSE passthrough (`<1 ms` overhead) with side-channel usage extraction.
  - **Canonical Prefix Byte-Diff Engine (`CanonicalPromptExtractor` + `PrefixDiffEngine`)**: Normalizes `system`, `tools`, `messages[]`, and Anthropic `cache_control` breakpoints into deterministic byte streams, pinpointing the exact `firstDivergentByteOffset`, leaf JSONPath, and root cause (`dynamicTimestampInSystem`, `toolOrderDrift`, `midHistoryMutation`, `missingCacheBreakpoint`, `ttlExpired`, `modelOrSystemSwitch`, or `cacheHit`).
  - **2026 Cost Ledger (`CostCalculator`)**: Built-in pricing tables for Claude 4/3.7, GPT-4.1/GPT-5/o3/o4-mini, Gemini 2.5 Pro/Flash, and DeepSeek V3/R1 (`actualUSD`, `savedUSD`, `wastedUSD`).
  - **SQLite WAL Store & Automatic Secret Redaction (`TraceStore` + `PIIRedactor`)**: Native `libsqlite3` (`PRAGMA journal_mode=WAL`) that strips `Authorization`, `x-api-key`, `sk-ant-*`, `sk-*`, `AIza*`, JWTs, and query-param keys before any bytes touch disk.
  - **Shadow Replay & CI Gate (`ShadowReplayEngine` + `CIGateEvaluator`)**: Offline simulation of tool sorting, dynamic timestamp stripping, and `cache_control` injection, plus JSON/terminal CI gates.
- **`prefixlens`** (MIT CLI executable): `proxy`, `replay`, `ci-check`, `demo`, `export`, and `stats`.

## Development & Tests

```bash
swift test
swift build -c release
```

## License

MIT License. See [LICENSE](LICENSE) for details.
