using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.Data.Sqlite;

namespace TokPulse.Core;

public sealed class UsageEvent
{
    public long? DedupHash { get; init; }
    public DateTimeOffset Timestamp { get; init; }
    public ProviderFamily Family { get; init; }
    public required string Model { get; init; }
    public bool LongContext { get; init; }
    public required TokenCounts Tokens { get; init; }
    public long? MessageMarker { get; init; }
    public bool DropIfMarkerSeen { get; init; }
    public bool MergeLargerDuplicate { get; init; }
}

public sealed record FileRecord(string Path, ProviderFamily Family, long Size, long Offset, long Identity, string? State);
public sealed record UsageRow(long Hour, string Model, bool Long, TokenCounts Tokens);

/// Hourly token aggregates + read offsets + dedup hashes. No content, no credentials. Same schema as macOS.
public sealed class UsageStore : IDisposable
{
    private readonly SqliteConnection _db;
    private readonly object _lock = new();
    private static readonly Dictionary<string, ProviderFamily> FamiliesByKey =
        Enum.GetValues<ProviderFamily>().ToDictionary(family => family.StorageKey(), StringComparer.Ordinal);
    public const int SchemaVersion = 2;

    public UsageStore(string? path)
    {
        if (path is not null) Directory.CreateDirectory(System.IO.Path.GetDirectoryName(path)!);
        _db = new SqliteConnection(path is null ? "Data Source=:memory:" : $"Data Source={path};Cache=Private");
        _db.Open();
        Exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA cache_size=-512; PRAGMA temp_store=MEMORY;");
        Migrate();
        EnsureQuotaTable();   // added without a version bump so usage aggregates are kept
    }

    public void Dispose() => _db.Dispose();

    private void Exec(string sql) { using var c = _db.CreateCommand(); c.CommandText = sql; c.ExecuteNonQuery(); }

    private void Migrate()
    {
        using var c = _db.CreateCommand(); c.CommandText = "PRAGMA user_version";
        var v = Convert.ToInt32(c.ExecuteScalar());
        if (v == SchemaVersion) return;
        Exec($"""
            DROP TABLE IF EXISTS files; DROP TABLE IF EXISTS seen; DROP TABLE IF EXISTS markers; DROP TABLE IF EXISTS usage; DROP TABLE IF EXISTS meta;
            CREATE TABLE files(path TEXT PRIMARY KEY, family TEXT NOT NULL, size INTEGER NOT NULL, offset INTEGER NOT NULL, inode INTEGER NOT NULL, state TEXT);
            CREATE TABLE seen(h INTEGER PRIMARY KEY, input INTEGER, output INTEGER, cw5m INTEGER, cw1h INTEGER, cr INTEGER) WITHOUT ROWID;
            CREATE TABLE markers(h INTEGER PRIMARY KEY) WITHOUT ROWID;
            CREATE TABLE usage(hour INTEGER NOT NULL, family TEXT NOT NULL, model TEXT NOT NULL, long INTEGER NOT NULL,
                input INTEGER NOT NULL, output INTEGER NOT NULL, cw5m INTEGER NOT NULL, cw1h INTEGER NOT NULL, cr INTEGER NOT NULL,
                reasoning INTEGER NOT NULL, requests INTEGER NOT NULL, PRIMARY KEY(hour, family, model, long)) WITHOUT ROWID;
            CREATE TABLE meta(k TEXT PRIMARY KEY, v TEXT);
            PRAGMA user_version={SchemaVersion};
            """);
    }

    private void EnsureQuotaTable() => Exec("""
        CREATE TABLE IF NOT EXISTS quota_samples(account TEXT NOT NULL, window TEXT NOT NULL, at INTEGER NOT NULL,
            used REAL NOT NULL, resets INTEGER, source TEXT NOT NULL, PRIMARY KEY(account, window, at)) WITHOUT ROWID;
        """);

    public sealed record QuotaSample(string Account, string Window, DateTimeOffset At, double Used, DateTimeOffset? ResetsAt, string Source);
    private DateTime _lastPrune = DateTime.MinValue;

    /// Idempotent per account/window/second; prunes > 35 days at most hourly.
    public void RecordQuota(IReadOnlyCollection<QuotaSample> samples)
    {
        if (samples.Count == 0) return;
        lock (_lock)
        {
            using var tx = _db.BeginTransaction();
            foreach (var q in samples)
            {
                using var c = Cmd(tx, "INSERT OR IGNORE INTO quota_samples(account,window,at,used,resets,source) VALUES($a,$w,$t,$u,$r,$s)",
                    ("$a", q.Account), ("$w", q.Window), ("$t", q.At.ToUnixTimeSeconds()), ("$u", q.Used),
                    ("$r", (object?)q.ResetsAt?.ToUnixTimeSeconds() ?? DBNull.Value), ("$s", q.Source));
                c.ExecuteNonQuery();
            }
            if (DateTime.UtcNow - _lastPrune > TimeSpan.FromHours(1))
            {
                _lastPrune = DateTime.UtcNow;
                using var d = Cmd(tx, "DELETE FROM quota_samples WHERE at < $c", ("$c", DateTimeOffset.UtcNow.AddDays(-35).ToUnixTimeSeconds()));
                d.ExecuteNonQuery();
            }
            tx.Commit();
        }
    }

    public List<QuotaSample> QuotaHistory(string account, string window, DateTimeOffset since)
    {
        lock (_lock)
        {
            using var c = _db.CreateCommand();
            c.CommandText = "SELECT at,used,resets,source FROM quota_samples WHERE account=$a AND window=$w AND at>=$s ORDER BY at";
            c.Parameters.AddWithValue("$a", account); c.Parameters.AddWithValue("$w", window); c.Parameters.AddWithValue("$s", since.ToUnixTimeSeconds());
            using var r = c.ExecuteReader();
            var list = new List<QuotaSample>();
            while (r.Read())
                list.Add(new QuotaSample(account, window, DateTimeOffset.FromUnixTimeSeconds(r.GetInt64(0)), r.GetDouble(1),
                                         r.IsDBNull(2) ? null : DateTimeOffset.FromUnixTimeSeconds(r.GetInt64(2)), r.GetString(3)));
            return list;
        }
    }

    public FileRecord? GetFile(string path)
    {
        lock (_lock)
        {
            using var c = _db.CreateCommand();
            c.CommandText = "SELECT family,size,offset,inode,state FROM files WHERE path=$p";
            c.Parameters.AddWithValue("$p", path);
            using var r = c.ExecuteReader();
            if (!r.Read()) return null;
            if (!FamiliesByKey.TryGetValue(r.GetString(0), out var family)) return null;
            return new FileRecord(path, family,
                                  r.GetInt64(1), r.GetInt64(2), r.GetInt64(3), r.IsDBNull(4) ? null : r.GetString(4));
        }
    }

    /// Events + new offset in one transaction (crash-safe: never double counts).
    public int Commit(IReadOnlyList<UsageEvent> events, FileRecord? file)
    {
        lock (_lock)
        {
            using var tx = _db.BeginTransaction();
            var accepted = 0;
            foreach (var e in events)
            {
                var t = e.Tokens;
                if (e.DropIfMarkerSeen && e.MessageMarker is { } mk)
                {
                    using var q = Cmd(tx, "SELECT 1 FROM markers WHERE h=$h", ("$h", mk));
                    if (q.ExecuteScalar() is not null) continue;
                }
                if (e.DedupHash is { } h)
                {
                    using var ins = Cmd(tx, "INSERT OR IGNORE INTO seen(h,input,output,cw5m,cw1h,cr) VALUES($h,$a,$b,$c,$d,$e)",
                        ("$h", h), ("$a", t.Input), ("$b", t.Output), ("$c", t.CacheWrite5m), ("$d", t.CacheWrite1h), ("$e", t.CacheRead));
                    if (ins.ExecuteNonQuery() == 0)
                    {
                        if (!e.MergeLargerDuplicate) continue;
                        using var get = Cmd(tx, "SELECT input,output,cw5m,cw1h,cr FROM seen WHERE h=$h", ("$h", h));
                        using var r = get.ExecuteReader();
                        if (!r.Read()) continue;
                        long[] old = { r.GetInt64(0), r.GetInt64(1), r.GetInt64(2), r.GetInt64(3), r.GetInt64(4) };
                        r.Close();
                        long[] nw = { t.Input, t.Output, t.CacheWrite5m, t.CacheWrite1h, t.CacheRead };
                        var delta = nw.Zip(old, (a, b) => Math.Max(0, a - b)).ToArray();
                        if (delta.All(d => d == 0)) continue;
                        var mx = nw.Zip(old, Math.Max).ToArray();
                        using (var set = Cmd(tx, "UPDATE seen SET input=$a,output=$b,cw5m=$c,cw1h=$d,cr=$e WHERE h=$h",
                                   ("$a", mx[0]), ("$b", mx[1]), ("$c", mx[2]), ("$d", mx[3]), ("$e", mx[4]), ("$h", h)))
                            set.ExecuteNonQuery();
                        t = new TokenCounts { Input = delta[0], Output = delta[1], CacheWrite5m = delta[2], CacheWrite1h = delta[3], CacheRead = delta[4] };
                    }
                }
                if (e.MessageMarker is { } m && !e.DropIfMarkerSeen)
                    using (var mp = Cmd(tx, "INSERT OR IGNORE INTO markers(h) VALUES($h)", ("$h", m))) mp.ExecuteNonQuery();
                var hour = e.Timestamp.ToUnixTimeSeconds() / 3600 * 3600;
                using var up = Cmd(tx, """
                    INSERT INTO usage(hour,family,model,long,input,output,cw5m,cw1h,cr,reasoning,requests) VALUES($hr,$f,$m,$l,$a,$b,$c,$d,$e,$g,$q)
                    ON CONFLICT(hour,family,model,long) DO UPDATE SET input=input+excluded.input, output=output+excluded.output,
                      cw5m=cw5m+excluded.cw5m, cw1h=cw1h+excluded.cw1h, cr=cr+excluded.cr, reasoning=reasoning+excluded.reasoning,
                      requests=requests+excluded.requests
                    """, ("$hr", hour), ("$f", e.Family.StorageKey()), ("$m", e.Model), ("$l", e.LongContext ? 1 : 0), ("$a", t.Input), ("$b", t.Output),
                    ("$c", t.CacheWrite5m), ("$d", t.CacheWrite1h), ("$e", t.CacheRead), ("$g", t.Reasoning), ("$q", t.Requests));
                up.ExecuteNonQuery();
                accepted++;
            }
            if (file is not null)
            {
                using var f = Cmd(tx, "INSERT OR REPLACE INTO files(path,family,size,offset,inode,state) VALUES($p,$f,$s,$o,$i,$st)",
                    ("$p", file.Path), ("$f", file.Family.StorageKey()), ("$s", file.Size), ("$o", file.Offset), ("$i", file.Identity), ("$st", (object?)file.State ?? DBNull.Value));
                f.ExecuteNonQuery();
            }
            tx.Commit();
            return accepted;
        }
    }

    private SqliteCommand Cmd(SqliteTransaction tx, string sql, params (string, object)[] ps)
    {
        var c = _db.CreateCommand(); c.Transaction = tx; c.CommandText = sql;
        foreach (var (k, v) in ps) c.Parameters.AddWithValue(k, v);
        return c;
    }

    public List<UsageRow> Rows(ProviderFamily? family, DateTimeOffset from, DateTimeOffset to)
    {
        lock (_lock)
        {
            using var c = _db.CreateCommand();
            var familyFilter = family.HasValue ? " AND family=$f" : "";
            c.CommandText = "SELECT hour,model,long,input,output,cw5m,cw1h,cr,reasoning,requests FROM usage WHERE hour>=$a AND hour<$b" + familyFilter + " ORDER BY hour";
            if (family is { } provider) c.Parameters.AddWithValue("$f", provider.StorageKey());
            c.Parameters.AddWithValue("$a", Math.Max(0, from.ToUnixTimeSeconds() / 3600 * 3600));
            c.Parameters.AddWithValue("$b", to.ToUnixTimeSeconds());
            using var r = c.ExecuteReader();
            var list = new List<UsageRow>();
            while (r.Read())
                list.Add(new UsageRow(r.GetInt64(0), r.GetString(1), r.GetInt64(2) != 0, new TokenCounts
                {
                    Input = r.GetInt64(3), Output = r.GetInt64(4), CacheWrite5m = r.GetInt64(5), CacheWrite1h = r.GetInt64(6),
                    CacheRead = r.GetInt64(7), Reasoning = r.GetInt64(8), Requests = r.GetInt64(9),
                }));
            return list;
        }
    }

    /// Releases SQLite page cache when the panel closes.
    public void ShrinkMemory() { lock (_lock) Exec("PRAGMA shrink_memory;"); }
}

// ───────────────────────────── Parsers ─────────────────────────────

public static class ClaudeLineParser
{
    public static readonly byte[] Prefilter = Encoding.UTF8.GetBytes("\"usage\"");

    public static UsageEvent? Parse(ReadOnlySpan<byte> line, string sessionFallback, PricingTable pricing)
    {
        JsonObject? o;
        try { o = JsonNode.Parse(line) as JsonObject; } catch { return null; }
        if (o is null) return null;
        var root = o;
        var msg = o.Obj("message");
        if (msg?["usage"] is null && o.Obj("data").Obj("message") is { } d && d.Obj("message") is { } inner) { root = d; msg = inner; }
        var usage = msg.Obj("usage");
        if (msg is null || usage is null) return null;
        if (root.Bool("isApiErrorMessage") == true) return null;
        var tsString = root.Str("timestamp");
        if (DateParse.Iso(tsString) is not { } ts) return null;
        if (usage.Num("input_tokens") is not { } input || usage.Num("output_tokens") is not { } output) return null;
        var model = msg.Str("model") ?? "unknown";
        if (model == "<synthetic>") return null;

        var t = new TokenCounts { Input = (long)input, Output = (long)output, CacheRead = (long)(usage.Num("cache_read_input_tokens") ?? 0), Requests = 1 };
        var cc = usage.Obj("cache_creation");
        if (cc is not null && (cc["ephemeral_5m_input_tokens"] is not null || cc["ephemeral_1h_input_tokens"] is not null))
        {
            t.CacheWrite5m = (long)(cc.Num("ephemeral_5m_input_tokens") ?? 0);
            t.CacheWrite1h = (long)(cc.Num("ephemeral_1h_input_tokens") ?? 0);
        }
        else t.CacheWrite5m = (long)(usage.Num("cache_creation_input_tokens") ?? 0);
        if (t.Total == 0) return null;

        var fast = usage.Str("speed") == "fast";
        var messageId = msg.Str("id");
        var requestId = root.Str("requestId");
        var session = root.Str("sessionId") ?? sessionFallback;
        string? key = messageId is null ? null : requestId is not null ? $"cl:{messageId}:{requestId}" : $"cl:{messageId}:{session}:{tsString}";
        return new UsageEvent
        {
            DedupHash = key is null ? null : Fnv.Hash64(key),
            Timestamp = ts, Family = ProviderFamily.Claude,
            Model = fast ? model + "-fast" : model,
            LongContext = pricing.IsLongContext(model, t.Input + t.CacheWrite + t.CacheRead),
            Tokens = t,
            MessageMarker = messageId is null ? null : Fnv.Hash64("clmid:" + messageId),
            DropIfMarkerSeen = root.Bool("isSidechain") == true,
            MergeLargerDuplicate = true,
        };
    }
}

public sealed class CodexFileState
{
    public string? Model { get; set; }
    public long? PrevInput { get; set; }
    public long? PrevCached { get; set; }
    public long? PrevCacheWrite { get; set; }
    public long? PrevOutput { get; set; }
    public long? PrevReasoning { get; set; }
}

public sealed record CodexRateLimitObservation(DateTimeOffset ObservedAt, List<QuotaWindow> Windows, string? PlanType);

public static class CodexLineParser
{
    public static readonly byte[][] Prefilters = { Encoding.UTF8.GetBytes("\"token_count\""), Encoding.UTF8.GetBytes("\"turn_context\"") };

    public static void Parse(ReadOnlySpan<byte> line, CodexFileState state, PricingTable pricing,
                             List<UsageEvent> usageOut, ref CodexRateLimitObservation? rlOut)
    {
        JsonObject? o;
        try { o = JsonNode.Parse(line) as JsonObject; } catch { return; }
        var payload = o.Obj("payload");
        if (o is null || payload is null) return;
        var type = o.Str("type");
        if (type == "turn_context")
        {
            if ((payload.Str("model") ?? payload.Str("model_name")) is { } m) state.Model = m;
            return;
        }
        if (type != "event_msg" || payload.Str("type") != "token_count") return;
        var tsString = o.Str("timestamp");
        if (DateParse.Iso(tsString) is not { } ts) return;
        if (payload.Obj("rate_limits") is { } rl && RateLimits(rl, ts) is { } obs && (rlOut is null || obs.ObservedAt > rlOut.ObservedAt)) rlOut = obs;

        var info = payload.Obj("info");
        if (info is null) return;
        if ((info.Str("model") ?? payload.Str("model")) is { } mm) state.Model = mm;
        var total = info.Obj("total_token_usage");
        var last = info.Obj("last_token_usage");
        static long N(JsonObject? d, string k) => (long)(d.Num(k) ?? 0);
        long tIn = N(total, "input_tokens"), tCached = N(total, "cached_input_tokens"), tCw = N(total, "cache_write_input_tokens");
        long tOut = N(total, "output_tokens"), tReason = N(total, "reasoning_output_tokens");
        var advanced = total is null || state.PrevInput != tIn || state.PrevOutput != tOut || state.PrevCached != tCached;
        long dIn, dCached, dCw, dOut, dReason;
        if (advanced && last is not null)
        {
            dIn = N(last, "input_tokens"); dCached = N(last, "cached_input_tokens"); dCw = N(last, "cache_write_input_tokens");
            dOut = N(last, "output_tokens"); dReason = N(last, "reasoning_output_tokens");
        }
        else if (advanced && total is not null)
        {
            dIn = Math.Max(0, tIn - (state.PrevInput ?? 0)); dCached = Math.Max(0, tCached - (state.PrevCached ?? 0));
            dCw = Math.Max(0, tCw - (state.PrevCacheWrite ?? 0)); dOut = Math.Max(0, tOut - (state.PrevOutput ?? 0));
            dReason = Math.Max(0, tReason - (state.PrevReasoning ?? 0));
        }
        else return; // cumulative total did not move: duplicate
        if (total is not null) { state.PrevInput = tIn; state.PrevCached = tCached; state.PrevCacheWrite = tCw; state.PrevOutput = tOut; state.PrevReasoning = tReason; }
        dCached = Math.Min(dCached, dIn);
        dCw = Math.Min(dCw, dIn - dCached);
        var t = new TokenCounts { Input = dIn - dCached - dCw, CacheRead = dCached, CacheWrite5m = dCw, Output = dOut, Reasoning = dReason, Requests = 1 };
        if (t.Total == 0) return;
        var model = state.Model ?? "gpt-5";
        usageOut.Add(new UsageEvent
        {
            DedupHash = Fnv.Hash64($"cx:{tsString}:{dIn}:{dCached}:{dOut}:{tIn}:{tOut}"),
            Timestamp = ts, Family = ProviderFamily.Codex, Model = model,
            LongContext = pricing.IsLongContext(model, dIn), Tokens = t,
        });
    }

    public static CodexRateLimitObservation? RateLimits(JsonObject rl, DateTimeOffset ts)
    {
        var id = rl.Str("limit_id") ?? rl.Str("limitId") ?? "codex";
        var windows = CodexAppServer.QuotaWindows(rl, id, QuotaDataSource.CodexSessionLog, ts);
        return windows.Count == 0 ? null : new CodexRateLimitObservation(ts, windows, rl.Str("plan_type"));
    }
}

/// Reads complete lines from an offset; a trailing partial line is left for the next read.
public static class JsonlTailReader
{
    public static long Read(string path, long offset, byte[][] prefilters, Action<ReadOnlyMemory<byte>> onLine)
    {
        using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1, FileOptions.SequentialScan);
        if (offset > fs.Length) return offset;
        fs.Seek(offset, SeekOrigin.Begin);
        var buf = new byte[256 * 1024];
        var carry = new MemoryStream();
        long consumed = offset;
        int n;
        while ((n = fs.Read(buf, 0, buf.Length)) > 0)
        {
            int lineStart = 0;
            for (int i = 0; i < n; i++)
            {
                if (buf[i] != (byte)'\n') continue;
                ReadOnlyMemory<byte> line;
                if (carry.Length > 0)
                {
                    carry.Write(buf, lineStart, i - lineStart);
                    line = carry.ToArray();
                    carry.SetLength(0);
                }
                else line = new ReadOnlyMemory<byte>(buf, lineStart, i - lineStart);
                consumed += line.Length + 1;
                if (line.Length > 0 && Matches(line.Span, prefilters)) onLine(line);
                lineStart = i + 1;
            }
            if (lineStart < n) carry.Write(buf, lineStart, n - lineStart);
        }
        return consumed;
    }

    private static bool Matches(ReadOnlySpan<byte> line, byte[][] needles)
    {
        if (needles.Length == 0) return true;
        foreach (var n in needles) if (line.IndexOf(n) >= 0) return true;
        return false;
    }
}

public sealed class UsageIngestor
{
    public sealed record Root(ProviderFamily Family, string Dir);
    public sealed record Result(int FilesRead, int EventsAccepted, long BytesRead);

    private readonly UsageStore _store;
    private readonly PricingTable _pricing;
    private readonly object _lock = new();
    private CodexRateLimitObservation? _codexRl;

    public UsageIngestor(UsageStore store, PricingTable pricing) { _store = store; _pricing = pricing; }

    public CodexRateLimitObservation? LatestCodexRateLimits { get { lock (_lock) return _codexRl; } }

    public static List<Root> DefaultRoots(TokPulsePaths paths, IEnumerable<string> claudeConfigDirs, string codexHome)
    {
        var roots = new List<Root>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var d in claudeConfigDirs.Append(Path.Combine(paths.Home, ".config", "claude")))
        {
            var p = Path.Combine(d, "projects");
            if (Directory.Exists(p) && seen.Add(Path.GetFullPath(p))) roots.Add(new Root(ProviderFamily.Claude, p));
        }
        foreach (var sub in new[] { "sessions", "archived_sessions" })
        {
            var p = Path.Combine(codexHome, sub);
            if (Directory.Exists(p)) roots.Add(new Root(ProviderFamily.Codex, p));
        }
        return roots;
    }

    public Result Scan(IEnumerable<Root> roots)
    {
        var files = new List<(string, ProviderFamily)>();
        foreach (var r in roots)
        {
            try { files.AddRange(Directory.EnumerateFiles(r.Dir, "*.jsonl", SearchOption.AllDirectories).Select(f => (f, r.Family))); }
            catch { /* unreadable dir */ }
        }
        files.Sort((a, b) => string.CompareOrdinal(a.Item1, b.Item1));
        int fr = 0, ev = 0; long bytes = 0;
        foreach (var (f, fam) in files) { var r = Ingest(f, fam); fr += r.FilesRead; ev += r.EventsAccepted; bytes += r.BytesRead; }
        return new Result(fr, ev, bytes);
    }

    public Result IngestChanged(IEnumerable<string> paths, IReadOnlyList<Root> roots)
    {
        int fr = 0, ev = 0; long bytes = 0;
        foreach (var p in paths.Distinct().Where(p => p.EndsWith(".jsonl")).OrderBy(p => p, StringComparer.Ordinal))
        {
            var root = roots.FirstOrDefault(r => p.StartsWith(r.Dir + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase));
            if (root is null) continue;
            var r = Ingest(p, root.Family); fr += r.FilesRead; ev += r.EventsAccepted; bytes += r.BytesRead;
        }
        return new Result(fr, ev, bytes);
    }

    /// File identity: creation time ticks (Windows has no cheap inode); replaced files get a new one.
    private static (long id, long size)? Identity(string path)
    {
        try { var fi = new FileInfo(path); return fi.Exists ? (fi.CreationTimeUtc.Ticks, fi.Length) : null; } catch { return null; }
    }

    public Result Ingest(string path, ProviderFamily family)
    {
        if (Identity(path) is not { } id) return new Result(0, 0, 0);
        var rec = _store.GetFile(path);
        long offset = 0;
        var codexState = new CodexFileState();
        if (rec is not null && rec.Identity == id.id && rec.Offset <= id.size)
        {
            if (rec.Size == id.size && rec.Offset == id.size) return new Result(0, 0, 0);
            offset = rec.Offset;
            if (family == ProviderFamily.Codex && rec.State is { } s)
                codexState = JsonSerializer.Deserialize<CodexFileState>(s) ?? new CodexFileState();
        }
        var events = new List<UsageEvent>();
        CodexRateLimitObservation? rl = null;
        var sessionFallback = Path.GetFileNameWithoutExtension(path);
        long consumed;
        try
        {
            consumed = JsonlTailReader.Read(path, offset, family == ProviderFamily.Claude ? new[] { ClaudeLineParser.Prefilter } : CodexLineParser.Prefilters, line =>
            {
                if (family == ProviderFamily.Claude)
                {
                    if (ClaudeLineParser.Parse(line.Span, sessionFallback, _pricing) is { } e) events.Add(e);
                }
                else CodexLineParser.Parse(line.Span, codexState, _pricing, events, ref rl);
            });
        }
        catch (IOException) { return new Result(0, 0, 0); }
        var state = family == ProviderFamily.Codex ? JsonSerializer.Serialize(codexState) : null;
        var accepted = _store.Commit(events, new FileRecord(path, family, id.size, consumed, id.id, state));
        if (rl is not null) lock (_lock) if (_codexRl is null || rl.ObservedAt > _codexRl.ObservedAt) _codexRl = rl;
        return new Result(1, accepted, consumed - offset);
    }
}

public sealed class UsageQuery
{
    private readonly UsageStore _store;
    private readonly PricingTable _pricing;
    private readonly TimeZoneInfo _tz;

    public UsageQuery(UsageStore store, PricingTable pricing, TimeZoneInfo? tz = null) { _store = store; _pricing = pricing; _tz = tz ?? TimeZoneInfo.Local; }

    public double? Cost(UsageRow r)
    {
        var model = r.Model; var mult = 1.0;
        if (model.EndsWith("-fast")) { model = model[..^5]; mult = _pricing.PriceFor(model)?.FastMultiplier ?? 1; }
        return _pricing.Cost(model, r.Tokens, r.Long) * mult;
    }

    public static string DisplayModel(string raw)
    {
        var fast = raw.EndsWith("-fast");
        var n = PricingTable.Normalize(fast ? raw[..^5] : raw);
        if (n.StartsWith("claude-")) n = n[7..];
        return fast ? n + " (fast)" : n;
    }

    private DateTimeOffset LocalDay(DateTime date) => new(date.Date, _tz.GetUtcOffset(date.Date));
    private DateTimeOffset LocalMidnight(DateTimeOffset now) => LocalDay(TimeZoneInfo.ConvertTime(now, _tz).Date);

    private string Day(long hour) => TimeZoneInfo.ConvertTime(DateTimeOffset.FromUnixTimeSeconds(hour), _tz).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
    public string MonthOf(DateTimeOffset d) => TimeZoneInfo.ConvertTime(d, _tz).ToString("yyyy-MM", CultureInfo.InvariantCulture);

    public long TodayTokens(DateTimeOffset now)
    {
        var start = LocalMidnight(now);
        return _store.Rows(null, start, now.AddHours(1)).Where(row => row.Hour >= start.ToUnixTimeSeconds()).Sum(row => row.Tokens.Total);
    }

    public UsageSummary Summary(ProviderFamily family, DateTimeOffset now)
    {
        var start = LocalMidnight(now);
        var today = new TokenCounts(); double cost = 0;
        var byModel = new Dictionary<string, (TokenCounts t, double c)>();
        var unpriced = new SortedSet<string>();
        DateTimeOffset? last = null;
        foreach (var r in _store.Rows(family, start, now.AddHours(1)))
        {
            if (DateTimeOffset.FromUnixTimeSeconds(r.Hour) < start.AddSeconds(-1)) continue;
            today += r.Tokens;
            var c = Cost(r);
            var key = DisplayModel(r.Model);
            if (c is null) unpriced.Add(key);
            var prev = byModel.TryGetValue(key, out var p) ? p : (new TokenCounts(), 0.0);
            byModel[key] = (prev.Item1 + r.Tokens, prev.Item2 + (c ?? 0));
            cost += c ?? 0;
            last = DateTimeOffset.FromUnixTimeSeconds(r.Hour);
        }
        return new UsageSummary
        {
            Family = family, Today = today, TodayCostUSD = cost, LastEventAt = last, UnpricedModels = unpriced.ToList(),
            TodayByModel = byModel.Select(kv => new ModelUsage(kv.Key, kv.Value.t, kv.Value.c)).OrderByDescending(m => m.Tokens.Total).ToList(),
        };
    }

    public MonthBilling Billing(ProviderFamily family, string month, DateTimeOffset now)
    {
        var y = int.Parse(month[..4], CultureInfo.InvariantCulture); var m = int.Parse(month[5..7], CultureInfo.InvariantCulture);
        var startLocal = new DateTime(y, m, 1);
        var start = new DateTimeOffset(startLocal, _tz.GetUtcOffset(startLocal));
        var endLocal = startLocal.AddMonths(1);
        var end = new DateTimeOffset(endLocal, _tz.GetUtcOffset(endLocal));
        var days = new Dictionary<string, (TokenCounts t, double c)>();
        var tokens = new TokenCounts();
        foreach (var r in _store.Rows(family, start, end))
        {
            var d = DateTimeOffset.FromUnixTimeSeconds(r.Hour);
            if (d < start || d >= end) continue;
            var key = Day(r.Hour);
            var prev = days.TryGetValue(key, out var p) ? p : (new TokenCounts(), 0.0);
            days[key] = (prev.Item1 + r.Tokens, prev.Item2 + (Cost(r) ?? 0));
            tokens += r.Tokens;
        }
        var list = new List<DayUsage>();
        var todayLocal = TimeZoneInfo.ConvertTime(now, _tz).Date;
        for (var d = startLocal; d < endLocal && d <= todayLocal; d = d.AddDays(1))
        {
            var key = d.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
            var v = days.TryGetValue(key, out var x) ? x : (new TokenCounts(), 0.0);
            list.Add(new DayUsage(key, v.Item1, v.Item2));
        }
        var total = list.Sum(d => d.CostUSD);
        var active = list.Count(d => d.Tokens.Total > 0);
        var peak = list.OrderByDescending(d => d.CostUSD).FirstOrDefault();
        return new MonthBilling(family, month, list, total, total / Math.Max(1, active), active, peak is { CostUSD: > 0 } ? peak : null, tokens);
    }

    /// Arbitrary range bucketed by local hour or day; every bucket present (zero-filled). Caps: 96 hours / 400 days.
    public RangeReport Range(ProviderFamily? family, DateTimeOffset from, DateTimeOffset to, UsageGranularity g)
    {
        DateTimeOffset BucketStart(DateTimeOffset date)
        {
            var local = TimeZoneInfo.ConvertTime(date, _tz);
            return g == UsageGranularity.Day ? LocalDay(local.Date) : local.AddTicks(-(local.Ticks % TimeSpan.TicksPerHour));
        }

        var start = BucketStart(from);
        var end = to > start ? to : start.AddSeconds(1);
        var cap = g == UsageGranularity.Day ? LocalDay(start.Date.AddDays(400)) : start.AddHours(96);
        if (end > cap) end = cap;
        var dateFormat = g == UsageGranularity.Day ? "yyyy-MM-dd" : "yyyy-MM-dd'T'HH";
        // DateTimeOffset compares instants, so the two occurrences of a repeated hour stay separate.
        var agg = new Dictionary<DateTimeOffset, (TokenCounts t, double c)>();
        var byModel = new Dictionary<string, (TokenCounts t, double c)>();
        var unpriced = new SortedSet<string>(StringComparer.Ordinal);
        var tokens = new TokenCounts();
        foreach (var r in _store.Rows(family, start, end))
        {
            var d = DateTimeOffset.FromUnixTimeSeconds(r.Hour);
            if (d < start || d >= end) continue;
            var price = Cost(r);
            var c = price ?? 0;
            var k = BucketStart(d);
            var p = agg.TryGetValue(k, out var x) ? x : (new TokenCounts(), 0.0); agg[k] = (p.Item1 + r.Tokens, p.Item2 + c);
            var mk = DisplayModel(r.Model);
            if (price is null) unpriced.Add(mk);
            var pm = byModel.TryGetValue(mk, out var y) ? y : (new TokenCounts(), 0.0); byModel[mk] = (pm.Item1 + r.Tokens, pm.Item2 + c);
            tokens += r.Tokens;
        }
        var buckets = new List<UsageBucket>();
        for (var t = start; t < end; t = g == UsageGranularity.Day ? LocalDay(t.Date.AddDays(1)) : TimeZoneInfo.ConvertTime(t.AddHours(1), _tz))
        {
            var v = agg.TryGetValue(t, out var z) ? z : (new TokenCounts(), 0.0);
            buckets.Add(new UsageBucket(t.ToString(dateFormat, CultureInfo.InvariantCulture), t, v.Item1, v.Item2));
        }
        var total = buckets.Sum(b => b.CostUSD);
        var active = buckets.Count(b => b.Tokens.Total > 0);
        var peak = buckets.OrderByDescending(b => b.CostUSD).FirstOrDefault();
        return new RangeReport(family, start, end, g, buckets, total, tokens, active, total / Math.Max(1, active), peak is { CostUSD: > 0 } ? peak : null,
                               byModel.Select(kv => new ModelUsage(kv.Key, kv.Value.t, kv.Value.c)).OrderByDescending(m => m.CostUSD).ToList(), unpriced.ToList());
    }

    /// The current Monday-based week and the preceding 12 weeks, through today.
    public List<UsageBucket> RecentActivity(ProviderFamily? family, DateTimeOffset now)
    {
        var today = LocalMidnight(now);
        var daysSinceMonday = ((int)today.DayOfWeek + 6) % 7;
        var start = LocalDay(today.Date.AddDays(-84 - daysSinceMonday));
        return Range(family, start, now > today ? now : today.AddSeconds(1), UsageGranularity.Day).Buckets;
    }

    public List<MonthSummary> MonthSummaries(ProviderFamily? family, DateTimeOffset now, int months = 12)
    {
        var local = TimeZoneInfo.ConvertTime(now, _tz);
        var fromLocal = new DateTime(local.Year, local.Month, 1).AddMonths(-(months - 1));
        var from = new DateTimeOffset(fromLocal, _tz.GetUtcOffset(fromLocal));
        var agg = new Dictionary<string, (double c, long t)>();
        foreach (var r in _store.Rows(family, from, now.AddHours(1)))
        {
            var key = MonthOf(DateTimeOffset.FromUnixTimeSeconds(r.Hour));
            var prev = agg.TryGetValue(key, out var p) ? p : (0, 0);
            agg[key] = (prev.Item1 + (Cost(r) ?? 0), prev.Item2 + r.Tokens.Total);
        }
        return agg.Select(kv => new MonthSummary(kv.Key, kv.Value.c, kv.Value.t)).OrderByDescending(x => x.Month).ToList();
    }
}
