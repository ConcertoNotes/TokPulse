import CoreFoundation
import Foundation

struct ClientUsageRecord {
    let id: String
    let timestamp: Date
    let model: String?
    let tokens: TokenCounts

    func event(_ family: ProviderFamily, pricing: PricingTable) -> UsageStore.Event? {
        guard !id.isEmpty, id.utf8.count <= 1024, tokens.total > 0 else { return nil }
        let model = model.flatMap { value in
            !value.isEmpty && value.utf8.count <= 160 && value.rangeOfCharacter(from: .controlCharacters) == nil ? value : nil
        } ?? "unknown"
        let prompt = tokens.input + tokens.cacheRead + tokens.cacheWrite
        var event = UsageStore.Event(dedupHash: fnv1a64("usage:\(family.rawValue):\(id)"), timestamp: timestamp, family: family,
                                     model: model, longContext: pricing.isLongContext(model: model, promptTokens: prompt), tokens: tokens)
        event.mergeLargerDuplicate = family == .devin
        return event
    }

    static func date(_ value: Any?) -> Date? {
        if let text = value as? String, let date = DateParse.iso8601(text) { return date }
        guard let number = number(value) else { return nil }
        let seconds = number >= 1_000_000_000_000 ? Double(number) / 1000 : Double(number)
        guard seconds >= 946_684_800, seconds < 4_102_444_800 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    static func number(_ value: Any?) -> Int64? {
        if let text = value as? String { return Int64(text) }
        guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        return Int64(exactly: num.doubleValue)
    }

    /// Counts are normalized into mutually exclusive categories before entering the shared store.
    static func counts(input: Int64, output: Int64, read: Int64 = 0, write: Int64 = 0, reasoning: Int64 = 0) -> TokenCounts? {
        guard [input, output, read, write, reasoning].allSatisfy({ (0...1_000_000_000_000).contains($0) }),
              reasoning <= output else { return nil }
        var t = TokenCounts()
        t.input = input; t.output = output; t.cacheRead = read; t.cacheWrite5m = write; t.reasoning = reasoning
        t.requests = 1
        return t.total > 0 ? t : nil
    }

    static func gemini(_ row: [String: Any]) -> Self? {
        guard row.str("type") == "gemini", let id = row.str("id"), let stamp = date(row["timestamp"]),
              let usage = row.dict("tokens"), let prompt = usage.count("input"), let output = usage.count("output") else { return nil }
        let cache = usage.count("cached") ?? 0, thoughts = usage.count("thoughts") ?? 0
        let tool = usage.count("tool") ?? 0
        // Some versions report tool prompt tokens in addition to promptTokenCount. Use the total
        // as confirmation before counting them separately.
        let extra = usage.count("total") == prompt + output + thoughts + tool ? tool : 0
        guard let tokens = counts(input: prompt - cache + extra, output: output + thoughts, read: cache, reasoning: thoughts) else { return nil }
        return .init(id: id, timestamp: stamp, model: row.str("model"), tokens: tokens)
    }

    static func kimi(_ row: [String: Any], session: String) -> Self? {
        guard row.str("type") == "usage.record", row.str("usageScope") == "turn", let stamp = date(row["time"]),
              let usage = row.dict("usage"), usage.str("source") != "estimated",
              let input = usage.count("inputOther"), let output = usage.count("output"),
              let tokens = counts(input: input, output: output, read: usage.count("inputCacheRead") ?? 0,
                                  write: usage.count("inputCacheCreation") ?? 0) else { return nil }
        let agent = row.str("agentId") ?? "main"
        let model = row.str("model")
        let milliseconds = Int64((stamp.timeIntervalSince1970 * 1000).rounded())
        let request = row.str("requestId") ?? "\(milliseconds):\(model ?? ""):\(tokens.input):\(tokens.output):\(tokens.cacheRead):\(tokens.cacheWrite)"
        return .init(id: "\(session):\(agent):\(request)", timestamp: stamp, model: model, tokens: tokens)
    }

    static func copilot(_ row: [String: Any]) -> Self? {
        guard row.str("type") == "session.usage_record", let id = row.str("id"), let stamp = date(row["timestamp"]),
              let data = row.dict("data"), let usage = data.dict("usage"),
              let prompt = usage.count("inputTokens"), let out = usage.count("outputTokens") else { return nil }
        let read = usage.count("cacheReadTokens") ?? 0, write = usage.count("cacheWriteTokens") ?? 0
        guard let tokens = counts(input: prompt - read - write, output: out, read: read, write: write,
                                  reasoning: min(out, usage.count("reasoningTokens") ?? 0)) else { return nil }
        return .init(id: id, timestamp: stamp, model: usage.str("model") ?? data.str("model"), tokens: tokens)
    }

    static func antigravity(_ row: [String: Any], session: String) -> Self? {
        guard row.str("type") == "PLANNER_RESPONSE", (row.str("status") ?? "DONE") == "DONE",
              let index = row.count("step_index"), let stamp = date(row["created_at"]),
              let input = row.count("input_tokens"), let output = row.count("output_tokens"),
              let tokens = counts(input: input, output: output, read: row.count("cache_read_tokens") ?? 0) else { return nil }
        return .init(id: "\(session.lowercased()):\(index)", timestamp: stamp, model: row.str("model"), tokens: tokens)
    }

    static func openCode(_ row: [String: Any]) -> Self? {
        guard row.str("role") == "assistant", let id = row.str("id"), let time = row.dict("time"),
              let stamp = date(time["completed"]), let usage = row.dict("tokens"),
              let input = usage.count("input"), let output = usage.count("output") else { return nil }
        let thought = usage.count("reasoning") ?? 0
        let read = usage.dict("cache")?.count("read") ?? 0, write = usage.dict("cache")?.count("write") ?? 0
        let total = usage.count("total")
        // OpenCode stores cache separately. Reasoning is separate in some model adapters and
        // included in output in others. The provider total disambiguates when present.
        let separate = total == nil || total == input + output + read + write + thought
        let visibleOutput = separate ? output + thought : output
        guard let tokens = counts(input: input, output: visibleOutput, read: read, write: write,
                                  reasoning: min(visibleOutput, thought)) else { return nil }
        return .init(id: id, timestamp: date(time["created"]) ?? stamp,
                     model: row.str("modelID"), tokens: tokens)
    }

    static func devin(_ row: [String: Any], session: String, fallbackModel: String?) -> Self? {
        guard row.str("kind") == "node", let node = row.dict("node"),
              let message = node.dict("message"), message.str("role") == "assistant",
              let metadata = message.dict("metadata"), let stamp = date(metadata["created_at"]) ?? date(message["created_at"])
                ?? date(message["timestamp"]) ?? date(node["created_at"]) ?? date(node["timestamp"]) ?? date(row["timestamp"]),
              let metrics = metadata.dict("metrics"), let input = metrics.count("input_tokens"), let output = metrics.count("output_tokens"),
              let tokens = counts(input: input, output: output) else { return nil }
        guard let id = metadata.str("request_id") ?? message.str("message_id") ?? node.count("id").map(String.init) else { return nil }
        return .init(id: "\(session):\(id)", timestamp: stamp, model: metadata.str("model") ?? fallbackModel, tokens: tokens)
    }
}

struct DshUsageJournal {
    private var session: String?
    private var model: String?
    private var seeded = false

    mutating func record(_ row: [String: Any]) -> ClientUsageRecord? {
        let data = row.dict("data")
        switch row.str("type") {
        case "session":
            session = row.str("id")
            seeded = row.bool("isSeeded") == true
        case "session/end-seed":
            seeded = false
        case "request/context", "model/selection":
            model = data?.str("model") ?? model
        case "request/header":
            model = data?.str("model") ?? data?.dict("header")?.dict("config")?.str("model") ?? model
        case "assistant/message":
            guard !seeded, let session, let seq = row.count("seq"), let stamp = ClientUsageRecord.date(row["time"]),
                  let usage = data?.dict("usage"), let input = usage.count("inputTokens"), let output = usage.count("outputTokens"),
                  let tokens = ClientUsageRecord.counts(input: input, output: output, read: usage.count("cacheReadTokens") ?? 0,
                                                       write: usage.count("cacheWriteTokens") ?? 0) else { return nil }
            return .init(id: "\(session):\(seq)", timestamp: stamp, model: model, tokens: tokens)
        default: break
        }
        return nil
    }
}

extension Dictionary where Key == String, Value == Any {
    fileprivate func count(_ key: String) -> Int64? {
        guard let value = ClientUsageRecord.number(self[key]), (0...1_000_000_000_000).contains(value) else { return nil }
        return value
    }
}
