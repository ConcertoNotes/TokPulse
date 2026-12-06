import Foundation

/// 64-bit FNV-1a, stable across runs and platforms (C# port uses the same function).
public func fnv1a64(_ s: String) -> Int64 {
    var h: UInt64 = 0xcbf29ce484222325
    for b in s.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
    return Int64(bitPattern: h)
}

public struct ParsedUsage: Sendable {
    public var event: UsageStore.Event
}

// MARK: - Claude Code

/// Parses one Claude Code transcript JSONL line. Only lines whose bytes contain `"usage"` are
/// decoded; message content is never retained.
public enum ClaudeLineParser {
    public static let prefilter = Array("\"usage\"".utf8)

    public static func parse(_ line: Data, sessionFallback: String, pricing: PricingTable) -> ParsedUsage? {
        guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return nil }
        var root = o
        var msg = o["message"] as? [String: Any]
        // Older Claude Code versions wrapped sub-agent progress: data.message.message.usage
        if msg?["usage"] == nil, let d = o.dict("data")?.dict("message"), let inner = d.dict("message") {
            root = d; msg = inner
        }
        guard let msg, let usage = msg["usage"] as? [String: Any] else { return nil }
        if root.bool("isApiErrorMessage") == true { return nil }
        guard let tsString = root.str("timestamp"), let ts = DateParse.iso8601(tsString) else { return nil }
        guard let input = usage.num("input_tokens"), let output = usage.num("output_tokens") else { return nil }
        let model = msg.str("model") ?? "unknown"
        if model == "<synthetic>" { return nil }

        var t = TokenCounts()
        t.input = Int64(input); t.output = Int64(output)
        t.cacheRead = Int64(usage.num("cache_read_input_tokens") ?? 0)
        if let cc = usage.dict("cache_creation"),
           cc["ephemeral_5m_input_tokens"] != nil || cc["ephemeral_1h_input_tokens"] != nil {
            t.cacheWrite5m = Int64(cc.num("ephemeral_5m_input_tokens") ?? 0)
            t.cacheWrite1h = Int64(cc.num("ephemeral_1h_input_tokens") ?? 0)
        } else {
            t.cacheWrite5m = Int64(usage.num("cache_creation_input_tokens") ?? 0)
        }
        t.requests = 1
        if t.total == 0 { return nil }

        let fast = usage.str("speed") == "fast"
        let modelKey = fast ? model + "-fast" : model
        let prompt = t.input + t.cacheWrite + t.cacheRead
        let long = pricing.isLongContext(model: model, promptTokens: prompt)

        let messageId = msg.str("id")
        let requestId = root.str("requestId")
        let session = root.str("sessionId") ?? sessionFallback
        var key: String?
        if let m = messageId {
            key = requestId.map { "cl:\(m):\($0)" } ?? "cl:\(m):\(session):\(tsString)"
        }
        var e = UsageStore.Event(dedupHash: key.map(fnv1a64), timestamp: ts, family: .claude, model: modelKey,
                                 longContext: long, tokens: t)
        // `/btw` side questions replay parent messages into sidechain files with the same message.id
        // but a new requestId; those replays must not be counted twice.
        e.messageMarker = messageId.map { fnv1a64("clmid:\($0)") }
        e.dropIfMarkerSeen = root.bool("isSidechain") == true
        e.mergeLargerDuplicate = true
        return ParsedUsage(event: e)
    }
}

// MARK: - Codex

/// Per-file Codex parser state, persisted with the read offset so incremental reads can
/// continue mid-file (cumulative totals → deltas need the previous total).
public struct CodexFileState: Codable, Sendable, Equatable {
    public var model: String?
    public var prevInput: Int64?
    public var prevCached: Int64?
    public var prevCacheWrite: Int64?
    public var prevOutput: Int64?
    public var prevReasoning: Int64?
    public init() {}
}

public struct CodexRateLimitObservation: Sendable, Equatable {
    public var observedAt: Date
    public var windows: [QuotaWindow]
    public var planType: String?
}

public enum CodexLineParser {
    public static let prefilters = [Array("\"token_count\"".utf8), Array("\"turn_context\"".utf8)]

    public enum Output {
        case usage(ParsedUsage)
        case rateLimits(CodexRateLimitObservation)
    }

    public static func parse(_ line: Data, state: inout CodexFileState, pricing: PricingTable) -> [Output] {
        guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let payload = o.dict("payload") else { return [] }
        let type = o.str("type")
        if type == "turn_context" {
            if let m = payload.str("model") ?? payload.str("model_name") { state.model = m }
            return []
        }
        guard type == "event_msg", payload.str("type") == "token_count",
              let tsString = o.str("timestamp"), let ts = DateParse.iso8601(tsString) else { return [] }
        var out: [Output] = []
        if let rl = payload.dict("rate_limits"), let obs = rateLimits(rl, at: ts) { out.append(.rateLimits(obs)) }

        guard let info = payload.dict("info") else { return out }
        if let m = info.str("model") ?? payload.str("model") { state.model = m }
        let total = info.dict("total_token_usage")
        let last = info.dict("last_token_usage")

        func n(_ d: [String: Any]?, _ k: String) -> Int64 { Int64(d?.num(k) ?? 0) }
        let tIn = n(total, "input_tokens"), tCached = n(total, "cached_input_tokens"), tCw = n(total, "cache_write_input_tokens")
        let tOut = n(total, "output_tokens"), tReason = n(total, "reasoning_output_tokens")

        let advanced = total == nil || state.prevInput != tIn || state.prevOutput != tOut || state.prevCached != tCached
        var dIn: Int64, dCached: Int64, dCw: Int64, dOut: Int64, dReason: Int64
        if advanced, let last {
            dIn = n(last, "input_tokens"); dCached = n(last, "cached_input_tokens"); dCw = n(last, "cache_write_input_tokens")
            dOut = n(last, "output_tokens"); dReason = n(last, "reasoning_output_tokens")
        } else if total != nil, advanced {
            dIn = max(0, tIn - (state.prevInput ?? 0)); dCached = max(0, tCached - (state.prevCached ?? 0))
            dCw = max(0, tCw - (state.prevCacheWrite ?? 0)); dOut = max(0, tOut - (state.prevOutput ?? 0))
            dReason = max(0, tReason - (state.prevReasoning ?? 0))
        } else {
            return out // duplicate event: cumulative total did not move
        }
        if total != nil {
            state.prevInput = tIn; state.prevCached = tCached; state.prevCacheWrite = tCw
            state.prevOutput = tOut; state.prevReasoning = tReason
        }
        dCached = min(dCached, dIn)
        dCw = min(dCw, dIn - dCached)
        var t = TokenCounts()
        t.input = dIn - dCached - dCw     // input_tokens already include cached tokens
        t.cacheRead = dCached
        t.cacheWrite5m = dCw
        t.output = dOut                    // includes reasoning
        t.reasoning = dReason
        t.requests = 1
        if t.total == 0 { return out }
        let model = state.model ?? "gpt-5"
        let long = pricing.isLongContext(model: model, promptTokens: dIn)
        // Forked sessions replay parent history with identical timestamps and totals → same key.
        let key = "cx:\(tsString):\(dIn):\(dCached):\(dOut):\(tIn):\(tOut)"
        out.append(.usage(ParsedUsage(event: .init(dedupHash: fnv1a64(key), timestamp: ts, family: .codex,
                                                   model: model, longContext: long, tokens: t))))
        return out
    }

    /// `rate_limits` attached to token_count events. In API-key mode every window is null.
    public static func rateLimits(_ rl: [String: Any], at ts: Date) -> CodexRateLimitObservation? {
        var windows: [QuotaWindow] = []
        for key in ["primary", "secondary"] {
            guard let w = rl.dict(key), let used = w.num("used_percent") ?? w.num("usedPercent") else { continue }
            let minutes = (w.num("window_minutes") ?? w.num("windowDurationMins")).map { Int($0) }
            var reset = DateParse.flexible(w["resets_at"] ?? w["resetsAt"])
            if reset == nil, let secs = w.num("resets_in_seconds") { reset = ts.addingTimeInterval(secs) }
            windows.append(QuotaWindow(id: key, label: QuotaLabels.forMinutes(minutes), usedPercent: used,
                                       resetsAt: reset, windowMinutes: minutes, observedAt: ts, source: .codexSessionLog))
        }
        guard !windows.isEmpty else { return nil }
        return CodexRateLimitObservation(observedAt: ts, windows: windows, planType: rl.str("plan_type"))
    }
}

// MARK: - Line reader

/// Reads complete lines from `offset` to EOF. A trailing partial line is NOT consumed so the
/// next incremental read picks it up once Claude Code / Codex finishes writing it.
public struct JSONLTailReader {
    public static func read(url: URL, from offset: Int64, prefilters: [[UInt8]],
                            maxBytes: Int64 = .max, onLine: (Data) -> Void) -> Int64 {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return offset }
        defer { try? fh.close() }
        do { try fh.seek(toOffset: UInt64(offset)) } catch { return offset }
        var consumed = offset
        var carry = Data()
        let chunk = 256 * 1024
        var readSoFar: Int64 = 0
        while readSoFar < maxBytes {
            let data: Data
            do { data = try autoreleasepool { try fh.read(upToCount: chunk) ?? Data() } } catch { break }
            if data.isEmpty { break }
            readSoFar += Int64(data.count)
            var buf = carry; buf.append(data)
            var start = buf.startIndex
            buf.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                let base = raw.bindMemory(to: UInt8.self)
                var i = 0
                let count = base.count
                var lineStart = 0
                while i < count {
                    if base[i] == 0x0A {
                        if i > lineStart, matches(base, lineStart, i, prefilters) {
                            onLine(Data(base[lineStart..<i]))
                        }
                        lineStart = i + 1
                    }
                    i += 1
                }
                start = buf.startIndex + lineStart
            }
            carry = Data(buf[start...])
            consumed = offset + readSoFar - Int64(carry.count)
        }
        return consumed
    }

    private static func matches(_ b: UnsafeBufferPointer<UInt8>, _ s: Int, _ e: Int, _ needles: [[UInt8]]) -> Bool {
        if needles.isEmpty { return true }
        for n in needles where n.count <= e - s {
            let first = n[0]
            var i = s
            let last = e - n.count
            while i <= last {
                if b[i] == first {
                    var j = 1
                    while j < n.count && b[i + j] == n[j] { j += 1 }
                    if j == n.count { return true }
                }
                i += 1
            }
        }
        return false
    }
}
