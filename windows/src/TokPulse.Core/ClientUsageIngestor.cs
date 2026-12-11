using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.Data.Sqlite;

namespace TokPulse.Core;

/// Reads known client history formats without opening authentication stores or writing client files.
public sealed class ClientUsageIngestor
{
    private const long SnapshotLimit = 64L * 1024 * 1024;
    private readonly UsageStore _store;
    private readonly PricingTable _pricing;
    private readonly string _home;
    private readonly IReadOnlyDictionary<string, string>? _environment;
    private readonly string[] _historyDirectories;
    private sealed record Input(ProviderFamily Family, string Path, string Session = "");

    public ClientUsageIngestor(UsageStore store, PricingTable pricing, string home, IReadOnlyDictionary<string, string>? environment = null)
    {
        _store = store;
        _pricing = pricing;
        _home = home;
        _environment = environment;
        _historyDirectories = GeminiRoots.Concat([KimiRoot, CopilotRoot, OpenCodeRoot, DevinRoot])
            .Concat(DshRoots).Concat(AntigravityRoots).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
    }

    private string? Variable(string name) => _environment is null ? Environment.GetEnvironmentVariable(name) : _environment.GetValueOrDefault(name);
    private static string Join(string path, params string[] tail) => Path.Combine([path, .. tail]);
    private string Root(string name, string fallback) => Variable(name) is { Length: > 0 } value && Path.IsPathFullyQualified(value)
        ? Path.GetFullPath(value) : fallback;
    private string GeminiHome => Root("GEMINI_CLI_HOME", _home);
    private string[] GeminiRoots => [Join(GeminiHome, ".gemini", "tmp"), Join(GeminiHome, ".cache", ".gemini", "tmp")];
    private string KimiRoot => Join(Root("KIMI_CODE_HOME", Join(_home, ".kimi-code")), "sessions");
    private string CopilotRoot => Join(Root("COPILOT_HOME", Join(_home, ".copilot")), "session-state");
    private IEnumerable<string> AntigravityRoots => new[] { "antigravity", "antigravity-cli", "antigravity-ide" }
        .Select(client => Join(_home, ".gemini", client, "brain"));
    private string DataHome => Root("XDG_DATA_HOME", Join(_home, ".local", "share"));
    private string OpenCodeRoot => Join(DataHome, "opencode");
    private string OpenCodeDb => Root("OPENCODE_DB", Join(OpenCodeRoot, "opencode.db"));
    private string DevinRoot => Root("DEVIN_SESSIONS_DIR", Join(DataHome, "devin"));
    private IEnumerable<string> DshRoots => new[] { Join(_home, ".dsh"), Root("DSH_HOME", Join(_home, ".dsh")) }
        .Select(path => Join(path, "sessions")).Distinct(StringComparer.OrdinalIgnoreCase);

    internal IEnumerable<string> WatchDirectories => _historyDirectories.Where(SafeDirectory);

    internal bool ChangedHistory(string path)
    {
        if (string.Equals(path, OpenCodeDb, StringComparison.OrdinalIgnoreCase)
            || string.Equals(path, OpenCodeDb + "-wal", StringComparison.OrdinalIgnoreCase)) return true;
        var extension = Path.GetExtension(path).ToLowerInvariant();
        return extension is ".json" or ".jsonl" or ".zstd" or ".zst" or ".db" or ".db-wal"
            && _historyDirectories.Any(dir => path.StartsWith(dir + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase));
    }

    public int Scan(CancellationToken cancellationToken = default)
    {
        var added = 0;
        foreach (var input in Inputs())
        {
            if (cancellationToken.IsCancellationRequested) break;
            try { added += Ingest(input); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException or SqliteException)
            {
                // A busy or incomplete client file is retried because its cursor was not committed.
            }
        }
        return added;
    }

    public int ImportCursor(string path)
    {
        var events = CursorUsageCsv.Read(path).Select(row => row.ToEvent(ProviderFamily.Cursor, _pricing)).OfType<UsageEvent>().ToList();
        if (events.Count == 0) throw new FormatException("CSV 中没有可导入的 Cursor Token 记录");
        return _store.Commit(events, null);
    }

    private IEnumerable<Input> Inputs()
    {
        foreach (var root in GeminiRoots)
        foreach (var project in Directories(root))
        {
            var chats = Join(project, "chats");
            foreach (var path in Files(chats).Where(path => Path.GetFileName(path).StartsWith("session-", StringComparison.Ordinal)
                && Path.GetExtension(path) is ".json" or ".jsonl"))
                yield return new(ProviderFamily.Gemini, path);
            foreach (var folder in Directories(chats))
            foreach (var path in Files(folder).Where(path => path.EndsWith(".jsonl", StringComparison.OrdinalIgnoreCase)))
                yield return new(ProviderFamily.Gemini, path);
        }
        foreach (var workspace in Directories(KimiRoot))
        foreach (var session in Directories(workspace))
        {
            var agents = Directories(Join(session, "agents"));
            foreach (var agent in agents)
                yield return new(ProviderFamily.Kimi, Join(agent, "wire.jsonl"), Path.GetFileName(session));
            if (!agents.Any(path => Path.GetFileName(path) == "main"))
                yield return new(ProviderFamily.Kimi, Join(session, "wire.jsonl"), Path.GetFileName(session));
        }
        foreach (var session in Directories(CopilotRoot))
            yield return new(ProviderFamily.Copilot, Join(session, "events.jsonl"));
        foreach (var root in AntigravityRoots)
        foreach (var session in Directories(root))
        {
            var logs = Join(session, ".system_generated", "logs");
            yield return new(ProviderFamily.Antigravity, Join(logs, "transcript_full.jsonl"), Path.GetFileName(session));
            foreach (var chunk in Files(Join(logs, "chunks", "transcript_full")).Where(path => Path.GetExtension(path) == ".jsonl"))
                yield return new(ProviderFamily.Antigravity, chunk, Path.GetFileName(session));
        }

        yield return new(ProviderFamily.OpenCode, OpenCodeDb);
        foreach (var folder in Directories(Join(OpenCodeRoot, "storage", "message")))
        foreach (var path in Files(folder).Where(path => Path.GetExtension(path) == ".json"))
            yield return new(ProviderFamily.OpenCode, path);

        // Both Devin Local and the CLI can share the same storage and request IDs.
        foreach (var dir in new[] { Join(DevinRoot, "cli"), DevinRoot })
        {
            yield return new(ProviderFamily.Devin, Join(dir, "sessions.db"));
            foreach (var session in Directories(Join(dir, "sessions")))
                yield return new(ProviderFamily.Devin, Join(session, "log.jsonl"), Path.GetFileName(session));
        }
        foreach (var root in DshRoots)
        foreach (var shard in Directories(root))
        foreach (var session in Directories(shard))
        foreach (var path in Files(session).Where(path => Path.GetExtension(path) is ".zstd" or ".zst" or ".jsonl"))
            yield return new(ProviderFamily.Dsh, path);
    }

    private static string[] Directories(string path) => SafeDirectory(path) ? List(path, Directory.GetDirectories).Where(SafeDirectory).ToArray() : [];
    private static string[] Files(string path) => SafeDirectory(path) ? List(path, Directory.GetFiles) : [];
    private static string[] List(string path, Func<string, string[]> enumerate)
    {
        try { return enumerate(path); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return []; }
    }
    private static bool SafeDirectory(string path)
    {
        try { return Directory.Exists(path) && (File.GetAttributes(path) & FileAttributes.ReparsePoint) == 0; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return false; }
    }

    private static (long Inode, long Size, string Stamp)? Identity(string path)
    {
        var f = new FileInfo(path);
        if (!f.Exists || (f.Attributes & FileAttributes.ReparsePoint) != 0) return null;
        return (f.CreationTimeUtc.Ticks, f.Length, $"{f.LastWriteTimeUtc.Ticks}:{f.Length}");
    }

    private int Ingest(Input input)
    {
        var path = input.Path;
        if (Identity(path) is not { } info) return 0;
        var old = _store.GetFile(path);
        if (old?.Family != input.Family || old.Identity != info.Inode) old = null;
        var extension = Path.GetExtension(path);
        bool database = extension == ".db" || input.Family == ProviderFamily.OpenCode && path == OpenCodeDb;
        bool jsonl = extension == ".jsonl";
        var stamp = database ? info.Stamp + ":" + Identity(path + "-wal")?.Stamp : info.Stamp;
        if (old?.State == stamp && (!jsonl || old.Offset == info.Size)) return 0;

        var events = new List<UsageEvent>();
        void Collect(ClientUsageRecord? row)
        {
            if (row?.ToEvent(input.Family, _pricing) is { } e) events.Add(e);
        }

        long offset = info.Size;
        if (database)
        {
            if (ClientUsageSqlite.Read(path, input.Family, old?.Offset ?? 0, Collect) is not { } cursor) return 0;
            offset = cursor;
        }
        else if (input.Family == ProviderFamily.Dsh)
        {
            var journal = new DshUsageJournal();
            if (extension == ".jsonl")
            {
                if (info.Size > SnapshotLimit) return 0;
                offset = JsonlTailReader.Read(path, 0, [], row => Collect(Parse(row.Span) is { } obj ? journal.Read(obj) : null));
            }
            else
            {
                if (DshArchive.Read(path, _home) is not { } contents) return 0;
                using var source = new StringReader(contents);
                while (source.ReadLine() is { } line)
                    if (Parse(line) is { } row) Collect(journal.Read(row));
            }
        }
        else if (jsonl)
        {
            var fallback = input.Family == ProviderFamily.Devin ? DevinModel(Path.GetDirectoryName(path)!) : null;
            long from = old is not null && old.Offset < info.Size ? old.Offset : 0;
            offset = JsonlTailReader.Read(path, from, [Encoding.UTF8.GetBytes(Filter(input.Family))], bytes =>
            {
                if (Parse(bytes.Span) is not { } row) return;
                Collect(input.Family switch
                {
                    ProviderFamily.Gemini => ClientUsageRecord.Gemini(row),
                    ProviderFamily.Kimi => ClientUsageRecord.Kimi(row, input.Session),
                    ProviderFamily.Copilot => ClientUsageRecord.Copilot(row),
                    ProviderFamily.Antigravity => ClientUsageRecord.Antigravity(row, input.Session),
                    ProviderFamily.Devin => ClientUsageRecord.Devin(row, input.Session, fallback),
                    _ => null,
                });
            });
        }
        else
        {
            if (ReadObject(path, info.Size) is not { } obj) return 0;
            if (input.Family == ProviderFamily.Gemini)
            {
                if (obj["messages"] is not JsonArray messages) return 0;
                foreach (var row in messages.OfType<JsonObject>()) Collect(ClientUsageRecord.Gemini(row));
            }
            else Collect(ClientUsageRecord.OpenCode(obj));
        }
        return _store.Commit(events, new FileRecord(path, input.Family, info.Size, offset, info.Inode, stamp));
    }

    private static string Filter(ProviderFamily family) => family switch
    {
        ProviderFamily.Gemini => "\"tokens\"",
        ProviderFamily.Kimi => "\"usage.record\"",
        ProviderFamily.Copilot => "\"session.usage_record\"",
        ProviderFamily.Antigravity => "\"PLANNER_RESPONSE\"",
        _ => "\"input_tokens\"",
    };

    private static JsonObject? ReadObject(string path, long size)
    {
        if (size > SnapshotLimit) return null;
        using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        try { return JsonNode.Parse(stream) as JsonObject; }
        catch (JsonException) { return null; }
    }

    private static string? DevinModel(string directory)
    {
        var path = Join(directory, "meta.json");
        return Identity(path) is { Size: <= 65_536 } id ? ReadObject(path, id.Size).Str("model") : null;
    }

    private static JsonObject? Parse(ReadOnlySpan<byte> data)
    {
        if (data.Length > 8 * 1024 * 1024) return null;
        try { return JsonNode.Parse(data) as JsonObject; }
        catch (JsonException) { return null; }
    }
    internal static JsonObject? Parse(string value)
    {
        try { return JsonNode.Parse(value) as JsonObject; }
        catch (JsonException) { return null; }
    }
}
