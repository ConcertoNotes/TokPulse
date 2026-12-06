# TOKPULSE shared protocol

Both platform implementations (Swift `TokPulseCore`, C# `TokPulse.Core`) are independent, in-process
re-implementations of the same rules. What they share is defined here and verified by tests on both sides:

| File | Purpose |
|---|---|
| `pricing.json` | API list-price table + matching rules (single source; copied into each build) |
| `snapshot.schema.json` | `MonitorSnapshot` — the state the panel renders, also the on-disk cache format |
| `statusline-capture.schema.json` | Whitelisted record written by the Claude Code status line helper |
| `fixtures/*.jsonl` | Golden inputs; both test suites assert identical token totals and costs |

Golden expectations (asserted in `macos/Tests` and `windows/tests`):

* `claude-transcript.jsonl` → input 16, output 210, cacheWrite5m 1000, cacheRead 21000, requests 3, cost $0.01418
  (streaming duplicates merged keeping the larger usage, `/btw` sidechain replay dropped, synthetic error skipped,
  `speed: fast` × fastMultiplier).
* `codex-rollout.jsonl` → non-cached input 500, cacheRead 2500, output 300 (reasoning 40), requests 2, cost $0.01275;
  rate limits primary 12.5 % / 300 min, secondary 40 % / 10080 min, plan `plus`.

Dedup key hash: 64-bit FNV-1a over the UTF-8 key string (`cl:<message.id>:<requestId>` /
`cx:<timestamp>:<last in>:<last cached>:<last out>:<total in>:<total out>`).
