using System.Text.Json.Nodes;

namespace TokPulse.Core;

/// Claude Desktop, detected independently. Reads ONLY `lastKnownAccountUuid` and `planUsageLastTrayOpenAt`
/// (config.json) and Desktop's own plan-usage-history.json (percent samples, no reset times). Never touches the
/// encrypted token cache, cookies or DPAPI/Keychain data.
/// Desktop only samples every 15 min while its tray usage menu was used in the last 24 h; otherwise it
/// records one sample per launch, so the file can be hours old.
public sealed record ClaudeDesktopSnapshot(bool Installed, string? AccountUuid, ClaudeDesktopSnapshot.Sample? LatestSample, bool HistoryFileFound)
{
    /// Every sample in Desktop's own history file (seeds the quota history curve).
    public List<Sample> AllSamples { get; init; } = new();
    /// Last time the user opened / refreshed Desktop's tray usage menu.
    public DateTimeOffset? LastTrayOpenAt { get; init; }

    /// Desktop keeps polling for 24 h after the tray was last used (observed in Desktop's log).
    public static readonly TimeSpan TrayPollWindow = TimeSpan.FromHours(24);
    /// Desktop's background poll interval while active.
    public static readonly TimeSpan PollInterval = TimeSpan.FromMinutes(15);

    /// Panel account id of the Desktop card (never shared with a Claude Code card).
    public string? AccountId => AccountUuid is null ? null : "claude-desktop:" + AccountUuid;

    /// Why the local record may lag, or null while it is fresh.
    public string? FreshnessHint(DateTimeOffset now)
    {
        if (LatestSample is not { } s || now - s.At <= PollInterval + TimeSpan.FromMinutes(5)) return null;
        if (LastTrayOpenAt is { } t && now - t < TrayPollWindow)
            return "Claude Desktop 约每 15 分钟记录一次额度；Desktop 未运行时不会更新";
        return "Claude Desktop 已暂停后台记录：点任务栏 Claude 图标 →「刷新」，之后 24 小时内每 15 分钟更新一次";
    }

    public List<UsageStore.QuotaSample> HistorySamples(string accountId)
    {
        var org = LatestSample?.OrganizationUuid;
        var src = QuotaDataSource.ClaudeDesktopLocalHistory.ToString();
        return AllSamples.Where(s => org is null || s.OrganizationUuid == org).SelectMany(s =>
        {
            var l = new List<UsageStore.QuotaSample>();
            if (s.FiveHourUsed is { } f) l.Add(new(accountId, "five_hour", s.At, f, null, src));
            if (s.SevenDayUsed is { } d) l.Add(new(accountId, "seven_day", s.At, d, null, src));
            return l;
        }).ToList();
    }

    public sealed record Sample(DateTimeOffset At, string? OrganizationUuid, double? FiveHourUsed, double? SevenDayUsed);

    public static ClaudeDesktopSnapshot Read(TokPulsePaths paths)
    {
        var installed = Directory.Exists(paths.ClaudeDesktopDir);
        if (OperatingSystem.IsWindows())
        {
            var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            installed |= Directory.Exists(Path.Combine(local, "AnthropicClaude")) || Directory.Exists(Path.Combine(local, "Programs", "Claude"));
        }
        else installed |= Directory.Exists("/Applications/Claude.app");
        var config = Json.Load(Path.Combine(paths.ClaudeDesktopDir, "config.json"));
        var historyPath = Path.Combine(paths.ClaudeDesktopDir, "plan-usage-history.json");
        var all = new List<Sample>();
        if (Json.Load(historyPath)?["samples"] is JsonArray arr)
            all = arr.OfType<JsonObject>().Select(s => (d: s.Num("t") is { } t ? DateParse.Epoch(t) : null, s))
                     .Where(x => x.d is not null).OrderBy(x => x.d)
                     .Select(x => { var u = x.s.Obj("u"); return new Sample(x.d!.Value, x.s.Str("org"), u.Num("fh"), u.Num("sd")); }).ToList();
        return new ClaudeDesktopSnapshot(installed || config is not null, config.Str("lastKnownAccountUuid"), all.LastOrDefault(), File.Exists(historyPath))
        {
            AllSamples = all,
            LastTrayOpenAt = config.Num("planUsageLastTrayOpenAt") is { } tray ? DateParse.Epoch(tray) : null,
        };
    }

    public AuthState? AuthState
    {
        get
        {
            if (!Installed) return null;
            var ev = new List<AuthEvidence>();
            if (AccountUuid is not null) ev.Add(new("Claude Desktop", "本地配置记录了最近登录的账号标识"));
            if (LatestSample is { } s) ev.Add(new("Claude Desktop", $"本地用量记录最近更新于 {s.At:O}"));
            return new AuthState
            {
                Client = ClientKind.ClaudeDesktop,
                Mode = AccountUuid is null ? AuthMode.LoggedOut : AuthMode.OfficialSubscription,
                Confidence = AccountUuid is null ? AuthConfidence.Weak : AuthConfidence.Configured,
                Evidence = ev,
                Notes = AccountUuid is null ? new() { "未检测到 Claude Desktop 登录账号" } : new(),
            };
        }
    }

    public AccountIdentity? Identity => AccountUuid is null ? null : new AccountIdentity { AccountUuid = AccountUuid, OrganizationUuid = LatestSample?.OrganizationUuid };

    public List<QuotaWindow> Windows
    {
        get
        {
            var w = new List<QuotaWindow>();
            if (LatestSample is not { } s) return w;
            if (s.FiveHourUsed is { } fh) w.Add(new QuotaWindow { Id = "five_hour", Label = QuotaLabels.Claude("five_hour"), UsedPercent = fh, WindowMinutes = 300, ObservedAt = s.At, Source = QuotaDataSource.ClaudeDesktopLocalHistory });
            if (s.SevenDayUsed is { } sd) w.Add(new QuotaWindow { Id = "seven_day", Label = QuotaLabels.Claude("seven_day"), UsedPercent = sd, WindowMinutes = 10080, ObservedAt = s.At, Source = QuotaDataSource.ClaudeDesktopLocalHistory });
            return w;
        }
    }
}

public sealed record CodexConfig(string? ModelProvider = null, string? ProviderBaseUrlHost = null, string? ForcedLoginMethod = null)
{
    /// Minimal TOML reader for top-level keys and [model_providers.<id>].
    public static CodexConfig Parse(string text)
    {
        var top = new Dictionary<string, string>();
        var providers = new Dictionary<string, Dictionary<string, string>>();
        string? section = null;
        foreach (var raw in text.Split('\n'))
        {
            var line = raw.Trim();
            if (line.Length == 0 || line.StartsWith('#')) continue;
            if (line.StartsWith('[')) { section = line.Trim('[', ']', ' '); continue; }
            var hash = line.IndexOf(" #", StringComparison.Ordinal); if (hash >= 0) line = line[..hash];
            var eq = line.IndexOf('='); if (eq < 0) continue;
            var key = line[..eq].Trim(); var val = line[(eq + 1)..].Trim().Trim('"', '\'');
            if (section is null) top[key] = val;
            else if (section.StartsWith("model_providers."))
            {
                var id = section["model_providers.".Length..].Trim('"', '\'');
                if (!providers.TryGetValue(id, out var d)) providers[id] = d = new();
                d[key] = val;
            }
        }
        var mp = top.GetValueOrDefault("model_provider");
        var host = mp is not null && providers.TryGetValue(mp, out var pd) ? Redact.HostFromUrl(pd.GetValueOrDefault("base_url")) : null;
        return new CodexConfig(mp, host, top.GetValueOrDefault("forced_login_method"));
    }
}

public sealed record CodexAccount(string? Type, string? MaskedEmail, string? PlanType)
{
    internal string? UserKey { get; init; }
    internal string? AccountKey { get; init; }
    internal bool Matches(CodexAccount other) => Type == other.Type &&
        (UserKey is null || other.UserKey is null || UserKey == other.UserKey) &&
        (AccountKey is null || other.AccountKey is null || AccountKey == other.AccountKey);
}

public sealed record CodexAuthInputs
{
    public required string CodexHome { get; init; }
    public bool AuthFileExists { get; init; }
    public string? AuthMode { get; init; }
    public bool HasStoredApiKey { get; init; }
    public bool HasChatGPTTokens { get; init; }
    public CodexConfig Config { get; init; } = new();
    public bool EnvApiKey { get; init; }
    public string? EnvBaseUrlHost { get; init; }
    public CodexAccount? AppServer { get; init; }
    public List<string> RecentSessionProviders { get; init; } = new();
    public DateTimeOffset Now { get; init; } = DateTimeOffset.UtcNow;

    public static CodexAuthInputs Collect(string codexHome, CodexAccount? appServer = null, List<string>? recent = null)
    {
        var auth = Json.Load(Path.Combine(codexHome, "auth.json"));
        var tokens = auth.Obj("tokens");
        string cfg = "";
        try { var p = Path.Combine(codexHome, "config.toml"); if (File.Exists(p)) cfg = File.ReadAllText(p); } catch { }
        return new CodexAuthInputs
        {
            CodexHome = codexHome, AuthFileExists = auth is not null, AuthMode = auth.Str("auth_mode"),
            HasStoredApiKey = auth.Str("OPENAI_API_KEY") is not null,
            HasChatGPTTokens = tokens.Str("access_token") is not null || tokens.Str("refresh_token") is not null,
            Config = CodexConfig.Parse(cfg),
            EnvApiKey = !string.IsNullOrEmpty(Environment.GetEnvironmentVariable("OPENAI_API_KEY")) || !string.IsNullOrEmpty(Environment.GetEnvironmentVariable("CODEX_API_KEY")),
            EnvBaseUrlHost = Redact.HostFromUrl(Environment.GetEnvironmentVariable("OPENAI_BASE_URL")),
            AppServer = appServer, RecentSessionProviders = recent ?? new(),
        };
    }

    public bool MayBeChatGPT => (Config.ModelProvider ?? "openai") == "openai" && (HasChatGPTTokens || AuthMode == "chatgpt");
}

public static class CodexAuthResolver
{
    public static (AuthState State, AccountIdentity? Identity) Resolve(CodexAuthInputs i, ClientKind client = ClientKind.CodexCLI)
    {
        var ev = new List<AuthEvidence>(); var notes = new List<string>();
        var provider = i.Config.ModelProvider ?? "openai";
        ev.Add(new("config.toml", $"model_provider={provider}"));
        ev.Add(new("auth.json", i.AuthFileExists ? $"auth_mode={i.AuthMode ?? "-"} apiKey={i.HasStoredApiKey.ToString().ToLowerInvariant()} chatgptTokens={i.HasChatGPTTokens.ToString().ToLowerInvariant()}" : "不存在"));
        AuthMode mode; string? host = null;
        if (provider != "openai") { mode = AuthMode.ThirdPartyApi; host = i.Config.ProviderBaseUrlHost; }
        else if (i.EnvBaseUrlHost is { } h && !h.EndsWith("openai.com")) { mode = AuthMode.ThirdPartyApi; host = h; }
        else if (i.AppServer?.Type is { } t)
        {
            ev.Add(new("codex app-server", $"account.type={t}"));
            mode = t switch
            {
                "chatgpt" => AuthMode.OfficialSubscription,
                "apiKey" => AuthMode.OfficialApiKey,
                "signedOut" => AuthMode.LoggedOut,
                _ => AuthMode.Unknown,
            };
        }
        else if (i.AuthMode == "chatgpt" || (i.HasChatGPTTokens && !i.HasStoredApiKey)) mode = AuthMode.OfficialSubscription;
        else if (i.HasStoredApiKey || i.AuthMode == "apikey" || i.EnvApiKey) mode = AuthMode.OfficialApiKey;
        else mode = i.AuthFileExists ? AuthMode.Unknown : AuthMode.LoggedOut;

        var observed = i.RecentSessionProviders.ToHashSet();
        if (observed.Count > 1 || (observed.Count == 1 && !observed.Contains(provider)))
        {
            ev.Add(new("会话日志", "近期会话的 model_provider: " + string.Join(", ", observed.OrderBy(x => x))));
            if (observed.Any(x => x != provider) && mode == AuthMode.OfficialSubscription)
            { mode = AuthMode.MixedMode; notes.Add("近期有会话使用了其他模型服务商（可能来自不同 profile 或命令行覆盖）"); }
        }
        var state = new AuthState { Client = client, Mode = mode, Confidence = i.AppServer is not null ? AuthConfidence.Observed : AuthConfidence.Configured,
                                    EndpointHost = host, ConfigDirectory = i.CodexHome, Evidence = ev, Notes = notes, DetectedAt = i.Now };
        AccountIdentity? id = (mode is AuthMode.OfficialSubscription or AuthMode.MixedMode) && i.AppServer is { Type: "chatgpt" } a
            ? new AccountIdentity { MaskedEmail = a.MaskedEmail, PlanLabel = Redact.PlanLabel(a.PlanType) } : null;
        return (state, id);
    }

    public static (List<string> Providers, bool DesktopSeen) RecentSessions(string codexHome, int limit = 8)
    {
        var root = Path.Combine(codexHome, "sessions");
        var providers = new List<string>(); var desktop = false;
        if (!Directory.Exists(root)) return (providers, false);
        IEnumerable<FileInfo> files;
        try { files = new DirectoryInfo(root).EnumerateFiles("*.jsonl", SearchOption.AllDirectories).OrderByDescending(f => f.LastWriteTimeUtc).Take(limit).ToList(); }
        catch { return (providers, false); }
        foreach (var f in files)
        {
            try
            {
                using var fs = new FileStream(f.FullName, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                using var r = new StreamReader(fs);
                var first = r.ReadLine();
                if (first is null || JsonNode.Parse(first) is not JsonObject o || o.Str("type") != "session_meta") continue;
                var p = o.Obj("payload");
                if (p.Str("model_provider") is { } mp) providers.Add(mp);
                if ((p.Str("originator") ?? "").Contains("desktop", StringComparison.OrdinalIgnoreCase)) desktop = true;
            }
            catch { }
        }
        return (providers, desktop);
    }
}
