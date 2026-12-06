using System.Text.Json.Nodes;
using TokPulse.Core;
using Xunit;

namespace TokPulse.Core.Tests;

// Same golden expectations as macos/Tests/TokPulseCoreTests (protocol/README.md).

public class PricingTests
{
    readonly PricingTable p = PricingTable.Bundled;

    [Fact] public void Normalization()
    {
        Assert.Equal("claude-sonnet-4-5", PricingTable.Normalize("claude-sonnet-4-5-20250929"));
        Assert.Equal("claude-opus-4-1", PricingTable.Normalize("us.anthropic.claude-opus-4-1-20250805-v1:0"));
        Assert.Equal("claude-opus-5-5", PricingTable.Normalize("claude-opus-5-5[1m]"));
        Assert.Equal("gpt-5-5", PricingTable.Normalize("gpt-5.5"));
    }

    [Fact] public void LookupNeverFallsBackToOtherVersion()
    {
        Assert.Equal(4, p.PriceFor("claude-opus-5-5")!.Input);
        Assert.Equal("gpt-5", p.PriceFor("gpt-5-codex")!.Key);
        Assert.Null(p.PriceFor("gpt-5.9"));
        Assert.Null(p.PriceFor("claude-opus-9"));
    }

    [Fact] public void CostAndTier()
    {
        var t = new TokenCounts { Input = 1_000_000, Output = 1_000_000, CacheWrite5m = 1_000_000, CacheWrite1h = 1_000_000, CacheRead = 1_000_000 };
        Assert.Equal(4 + 20 + 5 + 8 + 0.2, p.Cost("claude-opus-5-5", t)!.Value, 9);
        Assert.True(p.IsLongContext("claude-sonnet-4-5", 200_001));
        Assert.Equal(6 + 22.5 + 7.5 + 12 + 0.6, p.Cost("claude-sonnet-4-5", t, true)!.Value, 9);
    }
}

public class ParserTests
{
    static string Fixture(string n) => Path.Combine(AppContext.BaseDirectory, "Fixtures", n + ".jsonl");
    static string Copy(string n) { var t = Path.Combine(Path.GetTempPath(), Guid.NewGuid() + ".jsonl"); File.Copy(Fixture(n), t); return t; }
    static TokenCounts Sum(IEnumerable<UsageRow> rows) => rows.Aggregate(new TokenCounts(), (a, r) => a + r.Tokens);

    [Fact] public void ClaudeDedupStreamingSidechainErrors()
    {
        using var store = new UsageStore(null);
        var ing = new UsageIngestor(store, PricingTable.Bundled);
        var f = Copy("claude-transcript");
        ing.Ingest(f, ProviderFamily.Claude);
        var rows = store.Rows(ProviderFamily.Claude, DateTimeOffset.UnixEpoch, DateTimeOffset.MaxValue.AddYears(-1));
        var t = Sum(rows);
        Assert.Equal(16, t.Input); Assert.Equal(210, t.Output); Assert.Equal(1000, t.CacheWrite5m); Assert.Equal(21000, t.CacheRead); Assert.Equal(3, t.Requests);
        Assert.Contains(rows, r => r.Model == "claude-opus-4-6-fast");
        Assert.Equal(0, ing.Ingest(f, ProviderFamily.Claude).FilesRead);
        var q = new UsageQuery(store, PricingTable.Bundled);
        Assert.Equal(0.01418, rows.Sum(r => q.Cost(r) ?? 0), 9);
    }

    [Fact] public void IncrementalPartialLine()
    {
        using var store = new UsageStore(null);
        var ing = new UsageIngestor(store, PricingTable.Bundled);
        var lines = File.ReadAllLines(Fixture("claude-transcript"));
        var f = Path.Combine(Path.GetTempPath(), Guid.NewGuid() + ".jsonl");
        File.WriteAllText(f, lines[0] + "\n" + lines[1] + "\n" + lines[4][..40]);
        ing.Ingest(f, ProviderFamily.Claude);
        Assert.Equal(1, Sum(store.Rows(ProviderFamily.Claude, DateTimeOffset.UnixEpoch, DateTimeOffset.UtcNow.AddYears(5))).Requests);
        File.AppendAllText(f, lines[4][40..] + "\n");
        ing.Ingest(f, ProviderFamily.Claude);
        var t = Sum(store.Rows(ProviderFamily.Claude, DateTimeOffset.UnixEpoch, DateTimeOffset.UtcNow.AddYears(5)));
        Assert.Equal(2, t.Requests); Assert.Equal(150, t.Output);
    }

    [Fact] public void CodexDeltasAndRateLimits()
    {
        using var store = new UsageStore(null);
        var ing = new UsageIngestor(store, PricingTable.Bundled);
        ing.Ingest(Copy("codex-rollout"), ProviderFamily.Codex);
        var rows = store.Rows(ProviderFamily.Codex, DateTimeOffset.UnixEpoch, DateTimeOffset.UtcNow.AddYears(5));
        var t = Sum(rows);
        Assert.Equal(500, t.Input); Assert.Equal(2500, t.CacheRead); Assert.Equal(300, t.Output); Assert.Equal(40, t.Reasoning); Assert.Equal(2, t.Requests);
        Assert.Equal(0.01275, rows.Sum(r => new UsageQuery(store, PricingTable.Bundled).Cost(r) ?? 0), 9);
        var rl = ing.LatestCodexRateLimits!;
        Assert.Equal("plus", rl.PlanType);
        Assert.Equal(12.5, rl.Windows[0].UsedPercent);
        Assert.Equal("5 小时额度", rl.Windows[0].Label);
        Assert.Equal(DateTimeOffset.FromUnixTimeSeconds(1796600000), rl.Windows[0].ResetsAt);
        Assert.Equal("每周额度", rl.Windows[1].Label);
        Assert.Equal(DateParse.Iso("2026-12-01T10:00:10.000Z"), rl.Windows[1].ResetsAt);
    }

    [Fact] public void FnvMatchesSwift() => Assert.Equal(unchecked((long)0xcbf29ce484222325), Fnv.Hash64(""));
}

public class AuthTests
{
    readonly DateTimeOffset now = DateTimeOffset.FromUnixTimeSeconds(1_796_500_000);
    const string Dir = "/Users/u/.claude";
    readonly ClaudeOAuthAccount account = new("A-1", "O-1", "u***r@x.com", "claude_max");

    ClaudeCliStatus Cli(string m, bool loggedIn = true, string provider = "firstParty") => new(loggedIn, m, provider, Dir);
    StatusLineRecord Session(bool windows, string? host = null, bool token = false, DateTimeOffset? at = null) =>
        new(Guid.NewGuid().ToString(), at ?? now, Dir, "2", new StatusLineEnv(AuthToken: token, BaseUrlHost: host),
            windows ? new() { new QuotaWindow { Id = "five_hour", Label = "5h", UsedPercent = 20, ResetsAt = now.AddHours(1), ObservedAt = now } } : new(), false);
    ClaudeAuthResult R(ClaudeCliStatus? cli, ClaudeSettingsEvidence? s = null, List<StatusLineRecord>? sessions = null, List<string>? proj = null, List<string>? shell = null) =>
        ClaudeAuthResolver.Resolve(new ClaudeAuthInputs { ConfigDir = Dir, Cli = cli, CliAvailable = cli is not null, Settings = s ?? new(), Account = account,
                                                          ProjectOverrides = proj ?? new(), ShellOverrides = shell ?? new(), Sessions = sessions ?? new(), Now = now });

    [Fact] public void Official() { var r = R(Cli("claude.ai")); Assert.Equal(AuthMode.OfficialSubscription, r.State.Mode); Assert.Equal("Max", r.Identity!.PlanLabel); }

    [Fact] public void ThirdPartyOverridesLogin()
    {
        var s = new ClaudeSettingsEvidence { AuthToken = true, BaseUrlHost = "proxy.example.com" };
        var r = R(Cli("oauth_token"), s);
        Assert.Equal(AuthMode.ThirdPartyApi, r.State.Mode); Assert.Null(r.Identity); Assert.NotNull(r.RecordIdentity);
    }

    [Fact] public void ApiKeyCloudLoggedOutExpiredUnknown()
    {
        Assert.Equal(AuthMode.OfficialApiKey, R(Cli("api_key"), new ClaudeSettingsEvidence { ApiKey = true }).State.Mode);
        Assert.Equal(AuthMode.CloudProvider, R(Cli("third_party", provider: "bedrock"), new ClaudeSettingsEvidence { UseBedrock = true }).State.Mode);
        Assert.Equal(AuthMode.LoggedOut, R(Cli("none", false)).State.Mode);
        Assert.Equal(AuthMode.Expired, R(Cli("claude.ai") with { LoginExpiresAt = now.AddMinutes(-1) }).State.Mode);
        Assert.Equal(AuthMode.Unknown, R(null).State.Mode);
    }

    [Fact] public void MixedModes()
    {
        Assert.Equal(AuthMode.MixedMode, R(Cli("claude.ai"), sessions: new() { Session(true), Session(false, "proxy.example.com", true) }).State.Mode);
        Assert.Equal(AuthMode.MixedMode, R(Cli("claude.ai"), sessions: new() { Session(false, "proxy.example.com", true) }).State.Mode);
        Assert.Equal(AuthMode.OfficialSubscription, R(Cli("claude.ai"), sessions: new() { Session(false, "proxy.example.com", true, now.AddHours(-7)) }).State.Mode);
        Assert.Equal(AuthMode.MixedMode, R(Cli("claude.ai"), proj: new() { "x" }).State.Mode);
        Assert.Equal(AuthMode.MixedMode, R(Cli("claude.ai"), shell: new() { "ANTHROPIC_BASE_URL" }).State.Mode);
        Assert.Equal(AuthMode.OfficialSubscription, R(Cli("claude.ai"), shell: new() { "CLAUDE_CONFIG_DIR" }).State.Mode);
    }

    [Fact] public void Codex()
    {
        var third = CodexAuthResolver.Resolve(new CodexAuthInputs { CodexHome = "/h", AuthFileExists = true, HasStoredApiKey = true, Config = CodexConfig.Parse("model_provider = \"custom\"\n[model_providers.custom]\nbase_url = \"https://api.example.cn/v1\"") });
        Assert.Equal(AuthMode.ThirdPartyApi, third.State.Mode); Assert.Equal("api.example.cn", third.State.EndpointHost);
        var chat = CodexAuthResolver.Resolve(new CodexAuthInputs { CodexHome = "/h", AuthFileExists = true, AuthMode = "chatgpt", HasChatGPTTokens = true, AppServer = new("chatgpt", "a***b@c.com", "pro") });
        Assert.Equal(AuthMode.OfficialSubscription, chat.State.Mode); Assert.Equal("Pro", chat.Identity!.PlanLabel);
        Assert.Equal(AuthMode.LoggedOut, CodexAuthResolver.Resolve(new CodexAuthInputs { CodexHome = "/h" }).State.Mode);
    }
}

public class QuotaTests
{
    readonly DateTimeOffset now = DateTimeOffset.FromUnixTimeSeconds(1_796_500_000);
    ClaudeAuthResult Code(string uuid, AuthMode mode = AuthMode.OfficialSubscription)
    {
        var id = new AccountIdentity { AccountUuid = uuid, OrganizationUuid = "org", MaskedEmail = "m***@x.com", PlanLabel = "Pro" };
        return new(new AuthState { Client = ClientKind.ClaudeCode, Mode = mode, ConfigDirectory = "/c" }, mode == AuthMode.OfficialSubscription ? id : null, id);
    }
    StatusLineRecord Cap(double used, DateTimeOffset at, DateTimeOffset? reset) =>
        new("s", at, "/c", null, new StatusLineEnv(), new() { new QuotaWindow { Id = "five_hour", Label = "5h", UsedPercent = used, ResetsAt = reset, ObservedAt = at } }, false);
    ClaudeDesktopSnapshot Desk(string uuid, double used, DateTimeOffset at) => new(true, uuid, new(at, "org", used, 10), true);

    [Fact] public void ScenarioA_SameAccountStillSeparateCards()
    {
        var a = QuotaAggregator.ClaudeAccounts(new[] { (Code("u1"), new List<StatusLineRecord> { Cap(30, now.AddMinutes(-10), now.AddHours(1)) }) }, Desk("u1", 35, now.AddMinutes(-1)), now);
        Assert.Equal(2, a.Count);   // Code and Desktop are checked and shown separately, even on the same account
        Assert.Equal(new[] { ClientKind.ClaudeCode }, a[0].Clients);
        Assert.Equal(new[] { ClientKind.ClaudeDesktop }, a[1].Clients);
        Assert.NotEqual(a[0].Id, a[1].Id);
        var code = a[0].Windows.Single(w => w.Id == "five_hour");
        Assert.Equal(30, code.UsedPercent); Assert.Equal(now.AddHours(1), code.ResetsAt);
        var desk = a[1].Windows.Single(w => w.Id == "five_hour");
        Assert.Equal(35, desk.UsedPercent); Assert.Null(desk.ResetsAt);   // never borrowed from Code
        Assert.Equal("m***@x.com", a[1].Identity.MaskedEmail);
    }

    [Fact] public void DesktopFreshnessHint()
    {
        Assert.Null(Desk("u1", 5, now.AddMinutes(-1)).FreshnessHint(now));
        var d = Desk("u1", 5, now.AddHours(-1));
        Assert.Contains("刷新", d.FreshnessHint(now));                                         // tray never used → paused
        Assert.Contains("15 分钟", (d with { LastTrayOpenAt = now.AddHours(-2) }).FreshnessHint(now));
        Assert.Contains("刷新", (d with { LastTrayOpenAt = now.AddHours(-25) }).FreshnessHint(now));
        Assert.Equal("claude-desktop:u1", d.AccountId);
    }

    [Fact] public void Staleness()
    {
        var fh = new QuotaWindow { Id = "five_hour", Label = "5h", UsedPercent = 10, WindowMinutes = 300, ObservedAt = now.AddMinutes(-45), Source = QuotaDataSource.ClaudeDesktopLocalHistory };
        Assert.True(fh.IsStale(now)); Assert.True(fh.IsReliable(now)); Assert.False(fh.IsReliable(now.AddHours(1)));
        var wk = fh with { Id = "seven_day", WindowMinutes = 10080 };
        Assert.False(wk.IsStale(now));
    }

    [Fact] public void ScenarioBCD()
    {
        var b = QuotaAggregator.ClaudeAccounts(new[] { (Code("u1", AuthMode.ThirdPartyApi), new List<StatusLineRecord>()) }, Desk("u1", 5, now), now);
        Assert.Single(b); Assert.Equal(new[] { ClientKind.ClaudeDesktop }, b[0].Clients); Assert.Equal("m***@x.com", b[0].Identity.MaskedEmail);
        var c = QuotaAggregator.ClaudeAccounts(new[] { (Code("u1"), new List<StatusLineRecord> { Cap(30, now, null) }) }, Desk("u2", 5, now), now);
        Assert.Equal(2, c.Count); Assert.Null(c[1].Identity.MaskedEmail);
        var d = QuotaAggregator.ClaudeAccounts(Array.Empty<(ClaudeAuthResult, List<StatusLineRecord>)>(), Desk("u2", 5, now), now);
        Assert.Single(d);
    }

    [Fact] public void HealthAndThresholds()
    {
        var acc = new AccountQuota { Id = "a", Windows = new() {
            new QuotaWindow { Id = "five_hour", Label = "5h", UsedPercent = 75, ResetsAt = now.AddSeconds(100), ObservedAt = now.AddMinutes(-1) },
            new QuotaWindow { Id = "seven_day", Label = "7d", UsedPercent = 95, ResetsAt = now.AddSeconds(-10), ObservedAt = now.AddMinutes(-10) } } };
        Assert.Equal(HealthLevel.Warning, QuotaAggregator.Health(new[] { acc }, now).Level);
        Assert.Equal(HealthLevel.Unknown, QuotaAggregator.Health(Array.Empty<AccountQuota>(), now).Level);
        Assert.Equal(HealthLevel.Ok, EnumText.ForRemaining(31)); Assert.Equal(HealthLevel.Warning, EnumText.ForRemaining(30)); Assert.Equal(HealthLevel.Critical, EnumText.ForRemaining(9.9));
    }
}

public class StatusLineTests
{
    [Fact] public void InstallChainsUninstallRestores()
    {
        var root = Path.Combine(Path.GetTempPath(), "tp-" + Guid.NewGuid());
        var cfg = Path.Combine(root, "claude"); Directory.CreateDirectory(cfg);
        File.WriteAllText(Path.Combine(cfg, "settings.json"), "{\"model\":\"opus\",\"statusLine\":{\"type\":\"command\",\"command\":\"my.sh\",\"padding\":2}}");
        var paths = new TokPulsePaths { Home = root, AppData = Path.Combine(root, "app"), ClaudeDesktopDir = Path.Combine(root, "d"), ManagedClaudeSettings = Path.Combine(root, "m.json") };
        var inst = new StatusLineInstaller(paths, @"C:\Program Files\TokPulse\tokpulse-statusline.exe");
        inst.Install(cfg); inst.Install(cfg);
        var s = Json.Load(Path.Combine(cfg, "settings.json"))!;
        Assert.Contains("tokpulse-statusline", s.Obj("statusLine").Str("command"));
        Assert.Equal(2, s.Obj("statusLine").Num("padding"));
        Assert.Equal("opus", s.Str("model"));
        Assert.Equal(StatusLineInstaller.State.InstalledChained, inst.GetState(cfg));
        inst.Uninstall(cfg);
        var r = Json.Load(Path.Combine(cfg, "settings.json"))!;
        Assert.Equal("my.sh", r.Obj("statusLine").Str("command"));
        Assert.Equal(StatusLineInstaller.State.NotInstalled, inst.GetState(cfg));
    }

    [Fact] public void DefaultOnPolicy()
    {
        var root = Path.Combine(Path.GetTempPath(), "tp-" + Guid.NewGuid());
        string a = Path.Combine(root, "a"), b = Path.Combine(root, "b"), c = Path.Combine(root, "c"), missing = Path.Combine(root, "missing");
        foreach (var d in new[] { a, b, c }) Directory.CreateDirectory(d);
        const string orca = "{\"statusLine\":{\"type\":\"command\",\"command\":\"orca-statusline.sh\"}}";
        File.WriteAllText(Path.Combine(a, "settings.json"), orca);
        var paths = new TokPulsePaths { Home = root, AppData = Path.Combine(root, "app"), ClaudeDesktopDir = Path.Combine(root, "d"), ManagedClaudeSettings = Path.Combine(root, "m.json") };
        // Helper outside the temp directory (a temp-dir helper is treated as unstable and never installed).
        var inst = new StatusLineInstaller(paths, Path.Combine(Path.GetPathRoot(Path.GetFullPath(root))!, "Apps", "TokPulse", "tokpulse-statusline.exe"));
        Assert.Empty(inst.EnsureDefault(new[] { a, b, c, missing }, new HashSet<string> { c }));
        Assert.Equal(StatusLineInstaller.State.InstalledChained, inst.GetState(a));   // Orca's command chained
        Assert.Equal(StatusLineInstaller.State.Installed, inst.GetState(b));
        Assert.Equal(StatusLineInstaller.State.NotInstalled, inst.GetState(c));       // user switched it off
        Assert.False(Directory.Exists(missing));

        // Idempotent: a second pass writes nothing.
        var m1 = File.GetLastWriteTimeUtc(Path.Combine(a, "settings.json"));
        inst.EnsureDefault(new[] { a, b }, new HashSet<string>());
        Assert.Equal(m1, File.GetLastWriteTimeUtc(Path.Combine(a, "settings.json")));

        // Another tool takes the status line back → leave it alone.
        File.WriteAllText(Path.Combine(a, "settings.json"), orca);
        Assert.Equal(StatusLineInstaller.State.Replaced, inst.GetState(a));
        inst.EnsureDefault(new[] { a }, new HashSet<string>());
        Assert.Equal("orca-statusline.sh", Json.Load(Path.Combine(a, "settings.json")).Obj("statusLine").Str("command"));

        // App moved → helper path refreshed.
        var moved = new StatusLineInstaller(paths, Path.Combine(Path.GetPathRoot(Path.GetFullPath(root))!, "Other", "tokpulse-statusline.exe"));
        Assert.True(moved.NeedsPathUpdate(b));
        moved.EnsureDefault(new[] { b }, new HashSet<string>());
        Assert.False(moved.NeedsPathUpdate(b));

        // Temp-dir helper never installs.
        var temp = new StatusLineInstaller(paths, Path.Combine(Path.GetTempPath(), "x", "tokpulse-statusline.exe"));
        Assert.False(temp.HelperLooksStable);
        temp.EnsureDefault(new[] { c }, new HashSet<string>());
        Assert.Equal(StatusLineInstaller.State.NotInstalled, temp.GetState(c));
        try { Directory.Delete(root, true); } catch { }
    }

    [Fact] public void RecordWhitelistAndGateway()
    {
        var r = StatusLineRecord.Parse((JsonObject)JsonNode.Parse("{\"schema\":\"tokpulse.statusline/1\",\"session\":\"a\",\"capturedAt\":1796500000,\"configDir\":\"/c\",\"rateLimits\":{\"seven_day\":{\"usedPercentage\":41.2,\"resetsAt\":1796900000},\"five_hour\":{\"usedPercentage\":23.5,\"resetsAt\":1796510000}},\"gatewaySpendLimit\":false}")!)!;
        Assert.Equal(new[] { "five_hour", "seven_day" }, r.Windows.Select(w => w.Id));
        Assert.Equal(AuthMode.OfficialSubscription, r.ObservedMode!.Value.Mode);
        var g = StatusLineRecord.Parse((JsonObject)JsonNode.Parse("{\"schema\":\"tokpulse.statusline/1\",\"session\":\"g\",\"capturedAt\":1796500000,\"configDir\":\"/c\",\"rateLimits\":{},\"gatewaySpendLimit\":true}")!)!;
        Assert.Empty(g.Windows); Assert.Equal(AuthMode.CloudProvider, g.ObservedMode!.Value.Mode);
    }

    [Fact] public void Redaction()
    {
        Assert.Equal("a***h@gmail.com", Redact.Email("alice.smith@gmail.com"));
        Assert.Equal("100.71.*.*", Redact.HostFromUrl("http://user:pw@100.71.197.21:5002/v1?k=secret"));
        Assert.Equal("Max 20x", Redact.PlanLabel("claude_max_20x"));
    }

    [Fact] public void SnapshotJsonShapeMatchesSchema()
    {
        var snap = new MonitorSnapshot
        {
            GeneratedAt = DateTimeOffset.UnixEpoch, Health = HealthLevel.Ok,
            Claude = new FamilySnapshot { Family = ProviderFamily.Claude, Auth = new() { new AuthState { Client = ClientKind.ClaudeCode, Mode = AuthMode.ThirdPartyApi } } },
            Codex = new FamilySnapshot { Family = ProviderFamily.Codex }, StatusLine = new(new(), null, true),
        };
        var o = (JsonObject)JsonNode.Parse(SnapshotJson.Serialize(snap))!;
        Assert.Equal("tokpulse.snapshot/1", o.Str("schema"));
        Assert.Equal("ok", o.Str("health"));
        Assert.Equal("thirdPartyApi", o.Obj("claude")!["auth"]![0]!["mode"]!.GetValue<string>());
        Assert.Equal("claudeCode", o.Obj("claude")!["auth"]![0]!["client"]!.GetValue<string>());
        Assert.NotNull(SnapshotJson.Deserialize(SnapshotJson.Serialize(snap)));
    }
}
