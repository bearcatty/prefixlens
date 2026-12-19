# PrefixLens (`prefixlens`)

**Pinpoint the exact byte offset that broke your Anthropic, OpenAI, or Gemini prompt cache — locally, with zero MITM root certs and zero third-party dependencies.**

<p align="center">
  <a href="https://prefixlens.com">
    <img src="docs/prefixlens-hero.png" alt="PrefixLens native macOS prompt cache debugger showing exact byte-offset prefix divergence and Shadow Replay savings" width="960">
  </a>
</p>

Built in **Swift 6** with zero external packages. Includes the MIT-licensed CLI (`prefixlens`), the embeddable `PrefixLensCore` SwiftPM library, an offline Shadow Replay simulator, and a CI cache-hit-rate gate.

Want the native macOS SwiftUI desktop app with live visual byte-diff highlighting, multi-session timeline graphs, and menu-bar monitoring? Visit **[prefixlens.com](https://prefixlens.com)** or run:

```bash
brew install --cask bearcatty/tap/prefixlens
```

---

## Why PrefixLens Exists

Prompt caching cuts input token bills by up to 90%, yet a single drifted JSON key, injected UTC timestamp, or truncated mid-history message silently invalidates the entire prefix. Provider responses only tell you `cache_read_input_tokens: 0` — never **which byte** broke the prefix.

PrefixLens sits as a zero-MITM localhost reverse proxy (`127.0.0.1:4141`), streams SSE chunks straight through with `<1 ms` overhead, normalizes every turn into a canonical byte stream, and diffs consecutive turns down to the exact byte offset and leaf JSONPath.

---

## Architecture (Zero-MITM Reverse Proxy)

```
┌───────────────────────────┐   HTTP (localhost)   ┌───────────────────────────────────────┐   TLS (URLSession)   ┌───────────────────────────────┐
│  Claude Code / Agent SDK  │ ───────────────────► │  PrefixLens Proxy (127.0.0.1:4141)    │ ───────────────────► │  api.anthropic.com            │
│  ANTHROPIC_BASE_URL       │ ◄─────────────────── │  NWListener + zero-buffer SSE stream  │ ◄─────────────────── │  api.openai.com               │
│  OPENAI_BASE_URL          │   <1 ms passthrough  │  Side-channel CanonicalPrefixDiff     │   No root CA / MITM  │  generativelanguage.google... │
└───────────────────────────┘                      └──────────────────┬────────────────────┘                      └───────────────────────────────┘
                                                                      │ Strips API keys / JWTs before disk
                                                                      ▼
                                                   ┌───────────────────────────────────────┐
                                                   │  ~/.prefixlens/traces.sqlite (WAL)    │
                                                   │  • prefixlens stats / replay / export │
                                                   │  • prefixlens ci-check (exit 1 gate)  │
                                                   └───────────────────────────────────────┘
```

- **No root certificate installation**: swap one `*_BASE_URL` env var and keep standard system TLS upstream.
- **Automatic secret redaction**: `PIIRedactor` strips `Authorization`, `x-api-key`, `sk-ant-*`, `sk-*`, `AIza*`, JWTs, and query-param keys before any bytes touch SQLite.

---

## Real Diagnostic Output (Runnable in 5 Seconds)

Try it immediately against the built-in 18-turn multi-provider demo dataset:

```bash
brew install bearcatty/tap/prefixlens
prefixlens demo --reset
prefixlens ci-check ~/.prefixlens/traces.sqlite --min-hit-rate 0.85 --max-wasted-usd 0.50
```

Actual output from `prefixlens ci-check`:

```text
FAIL: PrefixLens CI Cache Gate
------------------------------------------------------------
Traces:     18
Hit Rate:   39.3% (min required: 85.0%)
Wasted USD: $0.0305 (max allowed: $0.5000)
Total Cost: $0.2100 (saved: $0.0628)

Gate Failure Reasons:
  ✗ Cache hit rate 39.3% is below minimum gate 85.0%

Cache Miss Violations (8):
  #3 [anthropic/claude-sonnet-4-20250514] session=claude-code-repo-refactor
     Cause:   dynamicTimestampInSystem | Path: system[0].text byte=1634 | Wasted: $0.0041
     Before:  .../dev/prefixlens-mac\nCurrent UTC: 2026-12-14T10:00:00Z\n[tools]name=bash_exec...
     After:   .../dev/prefixlens-mac\nCurrent UTC: 2026-12-14T10:02:36Z\n[tools]name=bash_exec...
  #5 [anthropic/claude-sonnet-4-20250514] session=claude-code-repo-refactor
     Cause:   toolOrderDrift | Path: tools[3].name byte=3131 | Wasted: $0.0043
     Before:  ...ath=type=string|pattern=type=string\n[tools]name=grep_search|description=Ripgrep...
     After:   ...ath=type=string|pattern=type=string\n[tools]name=read_file|description=Read line...
  #7 [anthropic/claude-sonnet-4-20250514] session=claude-code-repo-refactor
     Cause:   midHistoryMutation | Path: messages[1].content byte=4706 | Wasted: $0.0044
     Before:  ...d stress tests.\n[message]role=assistant|content=Inspecting ReverseProxyServer.swift...
     After:   ...d stress tests.\n[message]role=assistant|content=[TRUNCATED SUMMARY OF EARLIER TOOL OUTPUT]...
  #11 [openai/gpt-4.1] session=openai-research-agent
     Cause:   toolOrderDrift | Path: tools[1].function.name byte=1879 | Wasted: $0.0008
     Before:  ...tch pod logs\n[tools]type=function|function=name=prom_query|description=Execute PromQL...
     After:   ...tch pod logs\n[tools]type=function|function=name=trace_dns|description=Inspect CoreDNS...
  #15 [anthropic/claude-3-7-sonnet-20250219] session=anthropic-unoptimized-support-bot
     Cause:   missingCacheBreakpoint | Path: system[0].cache_control | Wasted: $0.0066
```

Run offline **Shadow Replay** to quantify deterministic fixes before touching production code:

```bash
prefixlens replay ~/.prefixlens/traces.sqlite
```

```text
PrefixLens Shadow Replay Simulation
============================================================
Traces Analyzed:           18
Baseline Cache Hit Rate:   39.3%
Simulated Cache Hit Rate:  59.7%
Baseline Cost (Replay):    $0.2100  (wasted: $0.0305)
Simulated Cost (Replay):   $0.1616  (wasted: $0.0094)
Immediate Replay Savings:  $0.0484

Fixes Simulated:
  • Dynamic Timestamps Stripped:   1
  • Tool Array Orders Stabilized:  2
  • Missing Cache Breakpoints:     2
```

---

## GitHub Actions CI Cache Gate (3-Line Copy-Paste)

Fail pull requests automatically when a prompt template edit drops your cache hit rate below 85%:

```yaml
- name: Prompt cache regression gate
  runs-on: macos-15
  run: |
    brew install bearcatty/tap/prefixlens
    prefixlens ci-check ./eval-traces.sqlite --min-hit-rate 0.85 --max-wasted-usd 0.50
```

---

## Install & Quick Start

### Homebrew (macOS 14+)

```bash
# CLI only (MIT open-core)
brew install bearcatty/tap/prefixlens

# Native macOS desktop app (SwiftUI visual diff + menu-bar monitor)
brew install --cask bearcatty/tap/prefixlens
```

### Build from Source (Swift 6.0+, macOS 14+)

```bash
git clone https://github.com/bearcatty/prefixlens.git
cd prefixlens
swift build -c release
cp .build/release/prefixlens /usr/local/bin/prefixlens
```

### Capture Live Agent Traffic

```bash
# 1. Start the zero-MITM localhost reverse proxy
prefixlens proxy --port 4141

# 2. Point your SDK or CLI agent at localhost
export ANTHROPIC_BASE_URL=http://127.0.0.1:4141/anthropic
export OPENAI_BASE_URL=http://127.0.0.1:4141/openai/v1
export GEMINI_API_BASE_URL=http://127.0.0.1:4141/gemini

# 3. Inspect stats, simulate fixes, or export a redacted diagnostic bundle
prefixlens stats ~/.prefixlens/traces.sqlite
prefixlens replay ~/.prefixlens/traces.sqlite
prefixlens export ~/.prefixlens/traces.sqlite --out diagnostic.prefixlens.json
```

---

## What's Inside `PrefixLensCore` (MIT SwiftPM Library)

- **`ReverseProxyServer`**: `Network.framework` (`NWListener`) + `URLSessionDataDelegate` bound to `127.0.0.1:4141`. Routes `/anthropic/*`, `/openai/*`, `/gemini/*`, `/openrouter/*`, `/custom/<host>/*`, and `--upstream <url>`. Zero-buffering chunked SSE passthrough (`<1 ms` overhead).
- **`CanonicalPromptExtractor` + `PrefixDiffEngine`**: Normalizes `system`, `tools`, `messages[]`, and Anthropic `cache_control` breakpoints into deterministic byte streams, pinpointing `firstDivergentByteOffset`, leaf JSONPath, and root cause (`dynamicTimestampInSystem`, `toolOrderDrift`, `midHistoryMutation`, `missingCacheBreakpoint`, `ttlExpired`, `modelOrSystemSwitch`, or `cacheHit`).
- **`CostCalculator`**: 2026 pricing tables for Claude 4/3.7, GPT-4.1/GPT-5/o3/o4-mini, Gemini 2.5 Pro/Flash, and DeepSeek V3/R1 (`actualUSD`, `savedUSD`, `wastedUSD`).
- **`TraceStore` + `PIIRedactor`**: Native `libsqlite3` (`PRAGMA journal_mode=WAL`) with automatic secret stripping before disk write.
- **`ShadowReplayEngine` + `CIGateEvaluator`**: Offline simulation of tool sorting, timestamp stripping, and `cache_control` injection, plus terminal/JSON CI gates.

## Development & Tests

```bash
swift test
swift build -c release
```

## Native macOS App & License

- Native macOS SwiftUI app: **[prefixlens.com](https://prefixlens.com)**
- CLI & `PrefixLensCore` library: **MIT License** — see [LICENSE](LICENSE).
