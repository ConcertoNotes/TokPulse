using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace TokPulse.Core;

public sealed record ClaudeCliStatus(bool? LoggedIn, string? AuthMethod, string? ApiProvider, string? ConfigDirectory,
                                     DateTimeOffset? LoginExpiresAt = null, string? SubscriptionType = null, string? MaskedEmail = null)
{
    public static ClaudeCliStatus? Parse(string json)
    {
        try
        {
            if (JsonNode.Parse(json) is not JsonObject o) return null;
            return new ClaudeCliStatus(o.Bool("loggedIn"), o.Str("authMethod"), o.Str("apiProvider"), o.Str("configDirectory"),
                                       DateParse.Flexible(o["loginExpiresAt"]), o.Str("subscriptionType"), Redact.Email(o.Str("email")));
        }
        catch { return null; }
    }
}

public sealed record ClaudeOAuthAccount(string? AccountUuid, string? OrganizationUuid, string? MaskedEmail, string? OrganizationType)
{
    public static ClaudeOAuthAccount? Load(string path) =>
        Json.Load(path).Obj("oauthAccount") is { } o
            ? new ClaudeOAuthAccount(o.Str("accountUuid"), o.Str("organizationUuid"), Redact.Email(o.Str("emailAddress")), o.Str("organizationType"))
            : null;
}

/// Presence flags + masked host only; secret values are never kept.
public sealed class ClaudeSettingsEvidence
{
    public bool UseBedrock, UseVertex, UseFoundry, AuthToken, ApiKey, OauthTokenEnv, ApiKeyHelper;
    public string? BaseUrlHost;
    public List<string> Sources = new();

    public static readonly string[] AuthKeys = { "ANTHROPIC_BASE_URL", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK",
                                                 "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY", "CLAUDE_CODE_OAUTH_TOKEN" };

    public void Apply(IReadOnlyDictionary<string, string> env, string source)
    {
        var touched = false;
        if (env.TryGetValue("CLAUDE_CODE_USE_BEDROCK", out var b)) { UseBedrock = EnvTruthy.IsTrue(b); touched = true; }
        if (env.TryGetValue("CLAUDE_CODE_USE_VERTEX", out var v)) { UseVertex = EnvTruthy.IsTrue(v); touched = true; }
        if (env.TryGetValue("CLAUDE_CODE_USE_FOUNDRY", out var f)) { UseFoundry = EnvTruthy.IsTrue(f); touched = true; }
        if (env.TryGetValue("ANTHROPIC_AUTH_TOKEN", out var t)) { AuthToken = t.Length > 0; touched = true; }
        if (env.TryGetValue("ANTHROPIC_API_KEY", out var k)) { ApiKey = k.Length > 0; touched = true; }
        if (env.TryGetValue("CLAUDE_CODE_OAUTH_TOKEN", out var o)) { OauthTokenEnv = o.Length > 0; touched = true; }
        if (env.TryGetValue("ANTHROPIC_BASE_URL", out var u)) { BaseUrlHost = Redact.HostFromUrl(u); touched = true; }
        if (touched) Sources.Add(source);
    }

    public bool CustomEndpoint => BaseUrlHost is { } h && !ClaudeEndpoints.IsOfficial(h);

    public static Dictionary<string, string> EnvOf(JsonObject? settings)
    {
        var d = new Dictionary<string, string>();
        if (settings.Obj("env") is { } env)
            foreach (var (k, v) in env)
                if (AuthKeys.Contains(k)) d[k] = v?.ToString() ?? "";
        return d;
    }
}

public sealed record ClaudeAuthInputs
{
    public required string ConfigDir { get; init; }
    public ClaudeCliStatus? Cli { get; init; }
    public bool CliAvailable { get; init; }
    public ClaudeSettingsEvidence Settings { get; init; } = new();
    public ClaudeOAuthAccount? Account { get; init; }
    public List<string> ProjectOverrides { get; init; } = new();
    public List<string> ShellOverrides { get; init; } = new();
    public List<StatusLineRecord> Sessions { get; init; } = new();
    public DateTimeOffset Now { get; init; } = DateTimeOffset.UtcNow;
}

public sealed record ClaudeAuthResult(AuthState State, AccountIdentity? Identity, AccountIdentity? RecordIdentity);

/// Pure decision logic — identical table to the Swift ClaudeAuthResolver (see docs/AUTH_DETECTION.md).
public static class ClaudeAuthResolver
{
    public static readonly TimeSpan ActiveSessionWindow = TimeSpan.FromHours(6);

    public static ClaudeAuthResult Resolve(ClaudeAuthInputs i)
    {
        var ev = new List<AuthEvidence>();
        var notes = new List<string>();
        var s = i.Settings;
        if (s.Sources.Count > 0) ev.Add(new("settings", "认证相关配置来自: " + string.Join(", ", s.Sources)));
        ev.Add(i.Cli is { } c0
            ? new("claude auth status", $"authMethod={c0.AuthMethod ?? "?"} apiProvider={c0.ApiProvider ?? "?"} loggedIn={c0.LoggedIn?.ToString().ToLowerInvariant() ?? "?"}")
            : new("claude auth status", i.CliAvailable ? "调用失败或超时" : "未找到 claude 可执行文件"));

        AuthMode mode; string? host = null, cloud = null;
        if (s.UseBedrock || s.UseVertex || s.UseFoundry)
        { mode = AuthMode.CloudProvider; cloud = s.UseBedrock ? "Amazon Bedrock" : s.UseVertex ? "Google Vertex AI" : "Microsoft Foundry"; }
        else if (i.Cli?.ApiProvider is { Length: > 0 } p && p != "firstParty") { mode = AuthMode.CloudProvider; cloud = p; }
        else if (s.AuthToken || s.ApiKey || s.ApiKeyHelper)
        {
            mode = s.CustomEndpoint ? AuthMode.ThirdPartyApi : AuthMode.OfficialApiKey; host = s.BaseUrlHost;
            if (s.ApiKey && !s.AuthToken) notes.Add("ANTHROPIC_API_KEY 仅在用户于交互模式中批准后生效");
        }
        else if (s.CustomEndpoint) { mode = AuthMode.ThirdPartyApi; host = s.BaseUrlHost; }
        else if (i.Cli is { } c)
        {
            mode = c.AuthMethod switch
            {
                "claude.ai" or "oauth_token" => AuthMode.OfficialSubscription,
                "api_key" or "api_key_helper" => AuthMode.OfficialApiKey,
                "third_party" => AuthMode.CloudProvider,
                "none" => AuthMode.LoggedOut,
                _ => c.LoggedIn == false ? AuthMode.LoggedOut : AuthMode.Unknown,
            };
            if (mode == AuthMode.CloudProvider) cloud = c.ApiProvider;
            if (mode == AuthMode.OfficialSubscription && c.LoginExpiresAt is { } exp && exp < i.Now) mode = AuthMode.Expired;
            if (c.LoggedIn == false && mode == AuthMode.OfficialSubscription) mode = AuthMode.LoggedOut;
        }
        else
        {
            mode = AuthMode.Unknown;   // a login record alone is not proof
            if (i.Account is not null) notes.Add("检测到官方登录记录，但无法通过 claude auth status 确认其是否生效");
        }
        var confidence = i.Cli is not null || s.Sources.Count > 0 ? AuthConfidence.Configured : AuthConfidence.Weak;

        var live = i.Sessions.Where(x => TokPulsePaths.PathEq(x.ConfigDir, i.ConfigDir) && i.Now - x.CapturedAt < ActiveSessionWindow).ToList();
        var observed = live.Select(x => x.ObservedMode).Where(x => x is not null).Select(x => x!.Value).ToList();
        var modes = observed.Select(x => x.Mode).ToHashSet();
        if (modes.Count > 0)
        {
            ev.Add(new("状态栏会话", $"{live.Count} 个活跃会话: " + string.Join(" / ", modes.Select(m => m.Label()).OrderBy(x => x))));
            if (modes.Count > 1) { mode = AuthMode.MixedMode; confidence = AuthConfidence.Observed; notes.Add("不同终端/项目中的 Claude Code 会话正在使用不同的认证方式"); }
            else
            {
                var only = observed[0];
                if (only.Mode == mode || mode is AuthMode.Unknown or AuthMode.LoggedOut)
                { mode = only.Mode; confidence = AuthConfidence.Observed; host ??= only.Host; cloud ??= only.Cloud; }
                else
                {
                    var label = mode == AuthMode.CloudProvider ? cloud ?? mode.Label() : mode.Label();
                    mode = AuthMode.MixedMode; confidence = AuthConfidence.Observed;
                    notes.Add($"配置文件显示为「{label}」，但正在运行的会话使用「{only.Mode.Label()}」");
                }
            }
        }
        if (i.ProjectOverrides.Count > 0)
        {
            ev.Add(new("项目配置", $"{i.ProjectOverrides.Count} 个项目覆盖了认证配置"));
            if (mode == AuthMode.OfficialSubscription)
            { mode = AuthMode.MixedMode; notes.Add($"{i.ProjectOverrides.Count} 个项目的 .claude/settings 覆盖了认证方式，在这些目录中启动的会话不使用官方订阅"); }
        }
        var authShell = i.ShellOverrides.Where(x => x != "CLAUDE_CONFIG_DIR").ToList();
        if (authShell.Count > 0)
        {
            ev.Add(new("shell 配置", "终端配置文件中设置了: " + string.Join(", ", authShell)));
            if (mode == AuthMode.OfficialSubscription && confidence != AuthConfidence.Observed)
            { mode = AuthMode.MixedMode; notes.Add("终端环境变量可能覆盖官方订阅；从终端启动的会话实际认证方式无法从桌面端确认"); }
        }

        var state = new AuthState { Client = ClientKind.ClaudeCode, Mode = mode, Confidence = confidence, EndpointHost = host, CloudProvider = cloud,
                                    ConfigDirectory = i.ConfigDir, Evidence = ev, Notes = notes, DetectedAt = i.Now };
        var record = i.Account is { } a
            ? new AccountIdentity { AccountUuid = a.AccountUuid, OrganizationUuid = a.OrganizationUuid, MaskedEmail = a.MaskedEmail, PlanLabel = Redact.PlanLabel(a.OrganizationType) }
            : null;
        var officialInvolved = mode is AuthMode.OfficialSubscription or AuthMode.Expired ||
                               (mode == AuthMode.MixedMode && (modes.Contains(AuthMode.OfficialSubscription) || i.Cli?.AuthMethod == "claude.ai"));
        AccountIdentity? identity = officialInvolved && i.Account is { } acct
            ? new AccountIdentity { AccountUuid = acct.AccountUuid, OrganizationUuid = acct.OrganizationUuid, MaskedEmail = acct.MaskedEmail ?? i.Cli?.MaskedEmail,
                                    PlanLabel = Redact.PlanLabel(i.Cli?.SubscriptionType ?? acct.OrganizationType) }
            : null;
        return new ClaudeAuthResult(state, identity, record);
    }
}

public sealed class ClaudeAuthCollector
{
    private readonly TokPulsePaths _paths;
    private readonly string? _claudeExe;
    public ClaudeAuthCollector(TokPulsePaths paths, string? claudeExe) { _paths = paths; _claudeExe = claudeExe; }

    public List<string> ConfigDirectories(IEnumerable<StatusLineRecord> sessions, ShellProfileScan shell)
    {
        var dirs = new List<string> { _paths.DefaultClaudeConfigDir };
        if (Environment.GetEnvironmentVariable("CLAUDE_CONFIG_DIR") is { Length: > 0 } e) dirs.Add(e);
        dirs.AddRange(shell.ConfigDirs);
        dirs.AddRange(sessions.Select(s => s.ConfigDir));
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        return dirs.Where(Directory.Exists).Select(Path.GetFullPath).Select(Path.TrimEndingDirectorySeparator)
                   .Where(seen.Add).ToList();
    }

    public ClaudeCliStatus? RunCli(string configDir)
    {
        if (_claudeExe is null) return null;
        var env = new Dictionary<string, string?>();
        env["CLAUDE_CONFIG_DIR"] = TokPulsePaths.PathEq(configDir, _paths.DefaultClaudeConfigDir) ? null : configDir;
        var r = ProcessRunner.Run(_claudeExe, new[] { "auth", "status" }, env, _paths.AppData, TimeSpan.FromSeconds(6));
        return r is null ? null : ClaudeCliStatus.Parse(r.Value.Stdout);
    }

    public ClaudeSettingsEvidence SettingsEvidence(string configDir)
    {
        var e = new ClaudeSettingsEvidence();
        var penv = ClaudeSettingsEvidence.AuthKeys.Select(k => (k, v: Environment.GetEnvironmentVariable(k))).Where(x => x.v is not null)
                                                   .ToDictionary(x => x.k, x => x.v!);
        e.Apply(penv, "进程环境变量");
        var user = Json.Load(Path.Combine(configDir, "settings.json"));
        e.Apply(ClaudeSettingsEvidence.EnvOf(user), "用户配置");
        if (user?["apiKeyHelper"] is not null) { e.ApiKeyHelper = true; e.Sources.Add("用户配置 apiKeyHelper"); }
        var managed = Json.Load(_paths.ManagedClaudeSettings);
        e.Apply(ClaudeSettingsEvidence.EnvOf(managed), "企业托管配置");
        if (managed?["apiKeyHelper"] is not null) { e.ApiKeyHelper = true; e.Sources.Add("企业托管配置 apiKeyHelper"); }
        return e;
    }

    public List<string> ProjectOverrides(string configDir)
    {
        var list = new List<string>();
        if (Json.Load(_paths.ClaudeGlobalState(configDir)).Obj("projects") is not { } projects) return list;
        foreach (var (path, _) in projects.Take(500))
        {
            foreach (var f in new[] { Path.Combine(".claude", "settings.json"), Path.Combine(".claude", "settings.local.json") })
            {
                var o = Json.Load(Path.Combine(path, f));
                if (o is null) continue;
                if (ClaudeSettingsEvidence.EnvOf(o).Count > 0 || o["apiKeyHelper"] is not null) { list.Add(Redact.Hash(path)); break; }
            }
        }
        return list;
    }
}

/// Read-only text scan of shell startup files (Git Bash / WSL-style profiles and PowerShell profile).
public sealed record ShellProfileScan(List<string> OverriddenVars, List<string> ConfigDirs)
{
    private static readonly Regex DirRx = new(@"CLAUDE_CONFIG_DIR\s*=\s*[""']?([^""'\s;]+)", RegexOptions.Compiled);

    public static ShellProfileScan Scan(string home)
    {
        var files = new List<string> { ".bashrc", ".bash_profile", ".profile", ".zshrc", ".zprofile", ".zshenv" }.Select(f => Path.Combine(home, f)).ToList();
        if (OperatingSystem.IsWindows())
        {
            var docs = Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments);
            files.Add(Path.Combine(docs, "PowerShell", "Microsoft.PowerShell_profile.ps1"));
            files.Add(Path.Combine(docs, "WindowsPowerShell", "Microsoft.PowerShell_profile.ps1"));
        }
        var names = ClaudeSettingsEvidence.AuthKeys.Append("CLAUDE_CONFIG_DIR").ToArray();
        var vars = new SortedSet<string>(); var dirs = new List<string>();
        foreach (var f in files)
        {
            string text;
            try { if (!File.Exists(f)) continue; text = File.ReadAllText(f); } catch { continue; }
            foreach (var raw in text.Split('\n'))
            {
                var line = raw.Trim();
                if (line.StartsWith('#')) continue;
                foreach (var n in names)
                    if (Regex.IsMatch(line, $@"(^|[\s;'""$:]){n}(\s*=|\s)")) vars.Add(n);
                var m = DirRx.Match(line);
                if (m.Success)
                {
                    var v = m.Groups[1].Value.Replace("$HOME", home);
                    if (v.StartsWith('~')) v = home + v[1..];
                    if (!v.Contains('$')) dirs.Add(v);
                }
            }
        }
        return new ShellProfileScan(vars.ToList(), dirs);
    }
}
