using System.Globalization;
using System.Text;
using System.Text.Json.Nodes;

namespace TokPulse.Core;

internal sealed record ClientUsageRecord(string Id, DateTimeOffset Timestamp, string? Model, TokenCounts Tokens)
{
    public UsageEvent? ToEvent(ProviderFamily family, PricingTable pricing)
    {
        if (string.IsNullOrEmpty(Id) || Encoding.UTF8.GetByteCount(Id) > 1024 || Tokens.Total <= 0) return null;
        var model = Model is { Length: > 0 and <= 160 } && !Model.Any(char.IsControl) ? Model : "unknown";
        return new UsageEvent
        {
            Family = family, Timestamp = Timestamp, Model = model, Tokens = Tokens,
            DedupHash = Fnv.Hash64($"usage:{family.StorageKey()}:{Id}"),
            LongContext = pricing.IsLongContext(model, Tokens.Input + Tokens.CacheRead + Tokens.CacheWrite),
            MergeLargerDuplicate = family == ProviderFamily.Devin,
        };
    }

    public static DateTimeOffset? TimestampOf(JsonObject? row, string key)
    {
        if (row.Str(key) is { } text && DateParse.Iso(text) is { } stamp) return stamp;
        return Epoch(row?.Num(key));
    }

    public static DateTimeOffset? Epoch(double? raw)
    {
        if (raw is not { } n || !double.IsFinite(n)) return null;
        var milliseconds = n >= 1_000_000_000_000 ? n : n * 1000;
        return milliseconds is >= 946_684_800_000 and < 4_102_444_800_000
            ? DateTimeOffset.FromUnixTimeMilliseconds((long)milliseconds) : null;
    }

    public static long? Count(JsonObject? row, string key)
    {
        var raw = row?.Num(key);
        return raw is >= 0 and <= 1_000_000_000_000 && raw.Value % 1 == 0 ? (long)raw.Value : null;
    }

    public static TokenCounts? Counts(long input, long output, long read = 0, long write = 0, long reasoning = 0)
    {
        if (reasoning > output || new[] { input, output, read, write, reasoning }.Any(value => value < 0 || value > 1_000_000_000_000))
            return null;
        var tokens = new TokenCounts { Input = input, Output = output, CacheRead = read, CacheWrite5m = write, Reasoning = reasoning, Requests = 1 };
        return tokens.Total > 0 ? tokens : null;
    }

    public static ClientUsageRecord? Gemini(JsonObject row)
    {
        var usage = row.Obj("tokens");
        if (row.Str("type") != "gemini" || row.Str("id") is not { } id || TimestampOf(row, "timestamp") is not { } stamp
            || Count(usage, "input") is not { } prompt || Count(usage, "output") is not { } output) return null;
        var cache = Count(usage, "cached") ?? 0;
        var thoughts = Count(usage, "thoughts") ?? 0;
        var tool = Count(usage, "tool") ?? 0;
        var extra = Count(usage, "total") == prompt + output + thoughts + tool ? tool : 0;
        var tokens = Counts(prompt - cache + extra, output + thoughts, cache, reasoning: thoughts);
        return tokens is null ? null : new(id, stamp, row.Str("model"), tokens);
    }

    public static ClientUsageRecord? Kimi(JsonObject row, string session)
    {
        var usage = row.Obj("usage");
        if (row.Str("type") != "usage.record" || row.Str("usageScope") != "turn" || usage.Str("source") == "estimated"
            || TimestampOf(row, "time") is not { } stamp || Count(usage, "inputOther") is not { } input || Count(usage, "output") is not { } output)
            return null;
        var tokens = Counts(input, output, Count(usage, "inputCacheRead") ?? 0, Count(usage, "inputCacheCreation") ?? 0);
        if (tokens is null) return null;
        var agent = row.Str("agentId") ?? "main";
        var model = row.Str("model");
        var request = row.Str("requestId") ?? $"{stamp.ToUnixTimeMilliseconds()}:{model}:{tokens.Input}:{tokens.Output}:{tokens.CacheRead}:{tokens.CacheWrite}";
        return new($"{session}:{agent}:{request}", stamp, model, tokens);
    }

    public static ClientUsageRecord? Copilot(JsonObject row)
    {
        var data = row.Obj("data");
        var usage = data.Obj("usage");
        if (row.Str("type") != "session.usage_record" || row.Str("id") is not { } id || TimestampOf(row, "timestamp") is not { } stamp
            || Count(usage, "inputTokens") is not { } prompt || Count(usage, "outputTokens") is not { } output) return null;
        var read = Count(usage, "cacheReadTokens") ?? 0;
        var write = Count(usage, "cacheWriteTokens") ?? 0;
        var tokens = Counts(prompt - read - write, output, read, write, Math.Min(output, Count(usage, "reasoningTokens") ?? 0));
        return tokens is null ? null : new(id, stamp, usage.Str("model") ?? data.Str("model"), tokens);
    }

    public static ClientUsageRecord? Antigravity(JsonObject row, string session)
    {
        if (row.Str("type") != "PLANNER_RESPONSE" || (row.Str("status") ?? "DONE") != "DONE"
            || Count(row, "step_index") is not { } step || TimestampOf(row, "created_at") is not { } stamp
            || Count(row, "input_tokens") is not { } input || Count(row, "output_tokens") is not { } output) return null;
        var tokens = Counts(input, output, Count(row, "cache_read_tokens") ?? 0);
        return tokens is null ? null : new($"{session.ToLowerInvariant()}:{step}", stamp, row.Str("model"), tokens);
    }

    public static ClientUsageRecord? OpenCode(JsonObject row)
    {
        var time = row.Obj("time");
        var usage = row.Obj("tokens");
        if (row.Str("role") != "assistant" || row.Str("id") is not { } id || TimestampOf(time, "completed") is not { } completed
            || Count(usage, "input") is not { } input || Count(usage, "output") is not { } output) return null;
        var read = Count(usage.Obj("cache"), "read") ?? 0;
        var write = Count(usage.Obj("cache"), "write") ?? 0;
        var thought = Count(usage, "reasoning") ?? 0;
        var total = Count(usage, "total");
        var combinedOutput = total is null || total == input + output + read + write + thought ? output + thought : output;
        var tokens = Counts(input, combinedOutput, read, write, Math.Min(combinedOutput, thought));
        return tokens is null ? null : new(id, TimestampOf(time, "created") ?? completed, row.Str("modelID"), tokens);
    }

    public static ClientUsageRecord? Devin(JsonObject row, string session, string? fallbackModel)
    {
        var node = row.Obj("node");
        var message = node.Obj("message");
        var meta = message.Obj("metadata");
        var usage = meta.Obj("metrics");
        var time = TimestampOf(meta, "created_at") ?? TimestampOf(message, "created_at") ?? TimestampOf(message, "timestamp")
            ?? TimestampOf(node, "created_at") ?? TimestampOf(node, "timestamp") ?? TimestampOf(row, "timestamp");
        var id = meta.Str("request_id") ?? message.Str("message_id") ?? Count(node, "id")?.ToString(CultureInfo.InvariantCulture);
        if (row.Str("kind") != "node" || message.Str("role") != "assistant" || time is not { } stamp || id is null
            || Count(usage, "input_tokens") is not { } input || Count(usage, "output_tokens") is not { } output) return null;
        var tokens = Counts(input, output);
        return tokens is null ? null : new($"{session}:{id}", stamp, meta.Str("model") ?? fallbackModel, tokens);
    }
}

internal sealed class DshUsageJournal
{
    private string? _session;
    private string? _model;
    private bool _seeded;

    public ClientUsageRecord? Read(JsonObject row)
    {
        var data = row.Obj("data");
        switch (row.Str("type"))
        {
            case "session":
                _session = row.Str("id");
                _seeded = row.Bool("isSeeded") is true;
                break;
            case "session/end-seed":
                _seeded = false;
                break;
            case "request/context":
            case "model/selection":
                _model = data.Str("model") ?? _model;
                break;
            case "request/header":
                _model = data.Str("model") ?? data.Obj("header").Obj("config").Str("model") ?? _model;
                break;
            case "assistant/message":
                var usage = data.Obj("usage");
                if (_seeded || _session is null || ClientUsageRecord.Count(row, "seq") is not { } seq
                    || ClientUsageRecord.TimestampOf(row, "time") is not { } stamp
                    || ClientUsageRecord.Count(usage, "inputTokens") is not { } input
                    || ClientUsageRecord.Count(usage, "outputTokens") is not { } output) break;
                var tokens = ClientUsageRecord.Counts(input, output, ClientUsageRecord.Count(usage, "cacheReadTokens") ?? 0,
                    ClientUsageRecord.Count(usage, "cacheWriteTokens") ?? 0);
                return tokens is null ? null : new($"{_session}:{seq}", stamp, _model, tokens);
        }
        return null;
    }
}
