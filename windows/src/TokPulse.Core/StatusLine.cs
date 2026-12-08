using System.Text.Json.Nodes;

namespace TokPulse.Core;

public static class QuotaLabels
{
    public static string Claude(string key) => key switch
    {
        "five_hour" => "5 小时额度",
        "seven_day" => "每周额度",
        "seven_day_opus" => "每周 Opus 额度",
        "seven_day_sonnet" => "每周 Sonnet 额度",
        _ => key.Replace("seven_day_", "每周 ").Replace("_", " "),
    };
    public static int? ClaudeMinutes(string key) => key == "five_hour" ? 300 : key.StartsWith("seven_day") ? 10080 : null;
    public static string ForMinutes(int? m)
    {
        if (m is not > 0) return "额度";
        if (m == 10080) return "每周额度";
        if (m % 1440 == 0) return $"{m / 1440} 天额度";
        if (m % 60 == 0) return $"{m / 60} 小时额度";
        return $"{m} 分钟额度";
    }
    public static int Order(string id) => id switch { "five_hour" or "primary" => 0, "seven_day" or "secondary" => 1, _ => 2 };
}

public static class ClaudeEndpoints
{
    public static bool IsOfficial(string host)
    {
        var h = host.ToLowerInvariant();
        return h == "api.anthropic.com" || h == "anthropic.com" || h.EndsWith(".anthropic.com");
    }
}

public sealed record StatusLineEnv(bool UseBedrock = false, bool UseVertex = false, bool UseFoundry = false, bool ApiKey = false,
                                   bool AuthToken = false, bool OauthTokenEnv = false, string? BaseUrlHost = null);

/// Whitelisted capture written by tokpulse-statusline (protocol/statusline-capture.schema.json).
public sealed record StatusLineRecord(string Session, DateTimeOffset CapturedAt, string ConfigDir, string? Version, StatusLineEnv Env,
                                      List<QuotaWindow> Windows, bool GatewaySpendLimit)
{
    public static StatusLineRecord? Parse(JsonObject o)
    {
        if (o.Str("schema") != "tokpulse.statusline/1" || o.Str("session") is not { } session || o.Num("capturedAt") is not { } ts ||
            o.Str("configDir") is not { } dir) return null;
        var captured = DateTimeOffset.FromUnixTimeSeconds((long)ts);
        var ev = o.Obj("env");
        var env = new StatusLineEnv(ev.Bool("useBedrock") ?? false, ev.Bool("useVertex") ?? false, ev.Bool("useFoundry") ?? false,
                                    ev.Bool("apiKey") ?? false, ev.Bool("authToken") ?? false, ev.Bool("oauthTokenEnv") ?? false, ev.Str("baseUrlHost"));
        var windows = new List<QuotaWindow>();
        if (o.Obj("rateLimits") is { } rl)
            foreach (var (key, v) in rl)
            {
                if (key == "spend_limit" || v is not JsonObject w || w.Num("usedPercentage") is not { } used) continue;
                windows.Add(new QuotaWindow { Id = key, Label = QuotaLabels.Claude(key), UsedPercent = used, ResetsAt = DateParse.Flexible(w["resetsAt"]),
                                              WindowMinutes = QuotaLabels.ClaudeMinutes(key), ObservedAt = captured, Source = QuotaDataSource.ClaudeStatusLine });
            }
        windows.Sort((a, b) => QuotaLabels.Order(a.Id).CompareTo(QuotaLabels.Order(b.Id)));
        return new StatusLineRecord(session, captured, dir, o.Str("version"), env, windows, o.Bool("gatewaySpendLimit") ?? false);
    }

    /// What the live session tells about its own auth (null = cannot decide yet).
    public (AuthMode Mode, string? Host, string? Cloud)? ObservedMode
    {
        get
        {
            if (Windows.Count > 0) return (AuthMode.OfficialSubscription, null, null);
            if (GatewaySpendLimit) return (AuthMode.CloudProvider, null, "Claude apps gateway");
            if (Env.UseBedrock) return (AuthMode.CloudProvider, null, "Amazon Bedrock");
            if (Env.UseVertex) return (AuthMode.CloudProvider, null, "Google Vertex AI");
            if (Env.UseFoundry) return (AuthMode.CloudProvider, null, "Microsoft Foundry");
            if (Env.BaseUrlHost is { } h && !ClaudeEndpoints.IsOfficial(h)) return (AuthMode.ThirdPartyApi, h, null);
            if (Env.AuthToken || Env.ApiKey) return (AuthMode.OfficialApiKey, Env.BaseUrlHost, null);
            return null;
        }
    }
}

public static class StatusLineReader
{
    public static List<StatusLineRecord> Records(string dir, DateTimeOffset now)
    {
        var list = new List<StatusLineRecord>();
        if (!Directory.Exists(dir)) return list;
        foreach (var f in Directory.EnumerateFiles(dir, "*.json"))
        {
            if (Json.Load(f) is not { } o || StatusLineRecord.Parse(o) is not { } r) continue;
            if ((now - r.CapturedAt).TotalDays > 14) { try { File.Delete(f); } catch { } continue; }
            list.Add(r);
        }
        return list.OrderByDescending(r => r.CapturedAt).ToList();
    }
}

/// Installer for a Claude Code config dir's statusLine (chains & restores the original). On by default
/// (EnsureDefault), switchable per directory in Settings.
public sealed class StatusLineInstaller
{
    /// Inconsistent: our command without a chain record (repairable).
    /// Replaced: we installed it, but another tool or the user has since replaced our command — the
    /// default-on policy leaves it alone (no tug-of-war); Settings can re-enable it.
    public enum State { NotInstalled, Installed, InstalledChained, Inconsistent, Replaced }
    private readonly TokPulsePaths _paths;
    private readonly string _helperPath;

    public StatusLineInstaller(TokPulsePaths paths, string helperPath) { _paths = paths; _helperPath = helperPath; }

    private static string SettingsPath(string dir) => Path.Combine(dir, "settings.json");
    private static bool IsOurs(JsonObject? line) => line.Str("command") is { } c && c.Contains("tokpulse-statusline", StringComparison.OrdinalIgnoreCase);

    // Claude Code on Windows runs status line commands through Git Bash when available; quote for POSIX shells.
    private string Command(string dir) =>
        $"\"{_helperPath.Replace("\\", "/")}\" --config-dir \"{dir.Replace("\\", "/")}\"";

    private JsonObject LoadChains() => Json.Load(_paths.StatusLineChainFile).Obj("chains") is { } c ? (JsonObject)c.DeepClone() : new JsonObject();
    private static string ChainKey(JsonObject chains, string dir) =>
        chains.Select(c => c.Key).FirstOrDefault(key => TokPulsePaths.PathEq(key, dir)) ?? dir;
    private void SaveChains(JsonObject chains) =>
        Json.WriteAtomically(_paths.StatusLineChainFile, new JsonObject { ["schema"] = "tokpulse.statusline-chain/1", ["chains"] = chains });

    public State GetState(string dir)
    {
        var ours = IsOurs(Json.Load(SettingsPath(dir)).Obj("statusLine"));
        var chains = LoadChains();
        var chain = chains.Obj(ChainKey(chains, dir));
        return (ours, chain is not null) switch
        {
            (true, true) => chain!["original"] is JsonObject ? State.InstalledChained : State.Installed,
            (true, false) => State.Inconsistent,
            (false, true) => State.Replaced,
            _ => State.NotInstalled,
        };
    }

    /// Our command is installed but points at a different helper path (the app was moved).
    public bool NeedsPathUpdate(string dir)
    {
        var line = Json.Load(SettingsPath(dir)).Obj("statusLine");
        return IsOurs(line) && line.Str("command") != Command(dir);
    }

    /// A helper inside a temp / extraction directory disappears later.
    public bool HelperLooksStable
    {
        get
        {
            var temp = Path.GetFullPath(Path.GetTempPath()).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            var helper = Path.GetFullPath(_helperPath);
            return !helper.StartsWith(temp + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase);
        }
    }

    /// Default-on policy: install into every existing config dir that was never set up and is not switched
    /// off by the user, and refresh a moved helper path. Dirs whose command was replaced after we installed
    /// it (Replaced) are left alone. Returns errors per directory.
    public Dictionary<string, string> EnsureDefault(IEnumerable<string> configDirs, ISet<string> optedOut)
    {
        var errors = new Dictionary<string, string>();
        if (!HelperLooksStable) return errors;
        foreach (var dir in configDirs)
        {
            if (optedOut.Any(d => TokPulsePaths.PathEq(d, dir)) || !Directory.Exists(dir)) continue;
            var st = GetState(dir);
            var install = st is State.NotInstalled or State.Inconsistent || (st != State.Replaced && NeedsPathUpdate(dir));
            if (!install) continue;
            try { Install(dir); } catch (Exception e) { errors[dir] = e.Message; }
        }
        return errors;
    }

    public void Install(string dir)
    {
        var path = SettingsPath(dir);
        JsonObject settings = new();
        if (File.Exists(path))
        {
            settings = Json.Load(path) ?? throw new InvalidDataException($"无法安全解析 {path}，未做任何修改。");
            _paths.EnsureDirectories();
            File.Copy(path, Path.Combine(_paths.BackupsDir, $"settings-{Redact.Hash(dir)}-{DateTime.UtcNow:yyyyMMddTHHmmssZ}.json"), overwrite: true);
        }
        var existing = settings.Obj("statusLine");
        var chains = LoadChains();
        var key = ChainKey(chains, dir);
        var chainChanged = false;
        if (!IsOurs(existing) || chains.Obj(key) is null)
        {
            // Fresh install, or our command without a chain record (repair: nothing to restore).
            var entry = new JsonObject { ["installedAt"] = DateTimeOffset.UtcNow.ToUnixTimeSeconds() };
            if (existing is not null && !IsOurs(existing)) entry["original"] = existing.DeepClone();
            chains[key] = entry;
            chainChanged = true;
        }
        // The helper looks up the command's --config-dir. Keep its key in sync when repairing
        // an older installation that used another spelling of the same directory.
        if (key != dir)
        {
            chains[dir] = chains[key]!.DeepClone();
            chains.Remove(key);
            chainChanged = true;
        }
        if (chainChanged) SaveChains(chains);
        var line = existing is not null ? (JsonObject)existing.DeepClone() : new JsonObject();
        line["type"] = "command";
        line["command"] = Command(dir);
        settings["statusLine"] = line;
        Json.WriteAtomically(path, settings);
    }

    public void Uninstall(string dir)
    {
        var path = SettingsPath(dir);
        var chains = LoadChains();
        var key = ChainKey(chains, dir);
        var entry = chains.Obj(key);
        if (Json.Load(path) is { } settings && IsOurs(settings.Obj("statusLine")))
        {
            if (entry?["original"] is JsonObject orig) settings["statusLine"] = orig.DeepClone();
            else settings.Remove("statusLine");
            Json.WriteAtomically(path, settings);
        }
        chains.Remove(key);
        SaveChains(chains);
    }
}
