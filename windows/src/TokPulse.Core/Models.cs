using System.Text.Json;
using System.Text.Json.Serialization;

namespace TokPulse.Core;

// Mirrors macos/Sources/TokPulseCore/Models.swift and protocol/snapshot.schema.json.

public enum ClientKind { ClaudeCode, ClaudeDesktop, CodexCLI, CodexDesktop }
public enum ProviderFamily { Claude, Codex, Antigravity, Cursor, Dsh, Gemini, Kimi, OpenCode, Copilot, Devin }
public enum AuthMode { OfficialSubscription, OfficialApiKey, ThirdPartyApi, CloudProvider, MixedMode, LoggedOut, Expired, Unknown }
public enum AuthConfidence { Observed, Configured, Weak }
public enum QuotaDataSource
{
    ClaudeStatusLine, ClaudeDesktopLocalHistory, CodexAppServer, CodexSessionLog,
    KimiClient, GeminiClient, CopilotClient, AntigravityClient,
}
public enum HealthLevel { Unknown = 0, Ok = 1, Warning = 2, Critical = 3 }
public enum Freshness { Live, Recent, Stale, None }

public static class EnumText
{
    public static string UsageName(this ProviderFamily family) => family switch
    {
        ProviderFamily.Claude => "Claude Code",
        ProviderFamily.Codex => "Codex",
        ProviderFamily.Antigravity => "Antigravity",
        ProviderFamily.Cursor => "Cursor",
        ProviderFamily.Dsh => "DeepSeek Harness",
        ProviderFamily.Gemini => "Gemini CLI",
        ProviderFamily.Kimi => "Kimi Code",
        ProviderFamily.OpenCode => "OpenCode",
        ProviderFamily.Copilot => "GitHub Copilot CLI",
        ProviderFamily.Devin => "Devin Local / CLI",
        _ => throw new ArgumentOutOfRangeException(nameof(family)),
    };

    internal static string StorageKey(this ProviderFamily family) => family switch
    {
        ProviderFamily.Gemini => "gemini-cli",
        ProviderFamily.Kimi => "kimi-code",
        ProviderFamily.Copilot => "copilot-cli",
        _ => family.ToString().ToLowerInvariant(),
    };

    public static string DisplayName(this ClientKind c) => c switch
    {
        ClientKind.ClaudeCode => "Claude Code",
        ClientKind.ClaudeDesktop => "Claude Desktop",
        ClientKind.CodexCLI => "Codex CLI",
        _ => "Codex Desktop",
    };

    public static string ShortName(this ClientKind c) => c switch
    {
        ClientKind.ClaudeCode => "Code",
        ClientKind.CodexCLI => "CLI",
        _ => "Desktop",
    };

    public static string Label(this AuthMode m) => m switch
    {
        AuthMode.OfficialSubscription => "官方订阅",
        AuthMode.OfficialApiKey => "官方 API Key",
        AuthMode.ThirdPartyApi => "第三方 API",
        AuthMode.CloudProvider => "云服务商",
        AuthMode.MixedMode => "混合模式",
        AuthMode.LoggedOut => "未登录",
        AuthMode.Expired => "登录已过期",
        _ => "未知",
    };

    public static bool IsApiMode(this AuthMode m) => m is AuthMode.OfficialApiKey or AuthMode.ThirdPartyApi or AuthMode.CloudProvider;
    public static bool CarriesSubscriptionQuota(this AuthMode m) => m == AuthMode.OfficialSubscription;

    public static string Label(this QuotaDataSource s) => s switch
    {
        QuotaDataSource.ClaudeStatusLine => "Claude Code 状态栏",
        QuotaDataSource.ClaudeDesktopLocalHistory => "Claude Desktop 本地记录",
        QuotaDataSource.CodexAppServer => "Codex 官方接口",
        QuotaDataSource.KimiClient => "Kimi Code",
        QuotaDataSource.GeminiClient => "Gemini CLI",
        QuotaDataSource.CopilotClient => "Copilot CLI",
        QuotaDataSource.AntigravityClient => "Antigravity CLI",
        _ => "Codex 会话日志",
    };

    public static HealthLevel ForRemaining(double remaining, double warningBelow = 30, double criticalBelow = 10)
        => remaining < criticalBelow ? HealthLevel.Critical : remaining <= warningBelow ? HealthLevel.Warning : HealthLevel.Ok;

    public static Freshness FreshnessOf(DateTimeOffset? d, DateTimeOffset now)
    {
        if (d is null) return Freshness.None;
        var age = (now - d.Value).TotalSeconds;
        return age < 600 ? Freshness.Live : age < 6 * 3600 ? Freshness.Recent : Freshness.Stale;
    }
}

public sealed record AuthEvidence(string Source, string Detail);

public sealed record AuthState
{
    public ClientKind Client { get; init; }
    public AuthMode Mode { get; init; }
    public AuthConfidence Confidence { get; init; }
    public string? EndpointHost { get; init; }
    public string? CloudProvider { get; init; }
    public string? ConfigDirectory { get; init; }
    public List<AuthEvidence> Evidence { get; init; } = new();
    public List<string> Notes { get; init; } = new();
    public DateTimeOffset DetectedAt { get; init; } = DateTimeOffset.UtcNow;

    public bool SameContent(AuthState o) =>
        Client == o.Client && Mode == o.Mode && Confidence == o.Confidence && EndpointHost == o.EndpointHost &&
        CloudProvider == o.CloudProvider && ConfigDirectory == o.ConfigDirectory &&
        Evidence.SequenceEqual(o.Evidence) && Notes.SequenceEqual(o.Notes);
}

public sealed record AccountIdentity
{
    private readonly string? _accountUuid;
    private readonly string? _organizationUuid;
    public string? AccountUuid { get => _accountUuid; init => _accountUuid = value?.ToLowerInvariant(); }
    public string? OrganizationUuid { get => _organizationUuid; init => _organizationUuid = value?.ToLowerInvariant(); }
    public string? MaskedEmail { get; init; }
    public string? PlanLabel { get; init; }

    /// Same account only when account UUIDs match and (if both known) organizations match.
    public bool ReliablyMatches(AccountIdentity other)
    {
        if (AccountUuid is null || other.AccountUuid is null || AccountUuid != other.AccountUuid) return false;
        if (OrganizationUuid is not null && other.OrganizationUuid is not null && OrganizationUuid != other.OrganizationUuid) return false;
        return true;
    }

    [JsonIgnore] public string? ShortId => AccountUuid is { Length: >= 4 } a ? a[^4..] : null;
}

public sealed record QuotaWindow
{
    private readonly double _used;
    public required string Id { get; init; }
    public required string Label { get; init; }
    public double UsedPercent { get => _used; init => _used = Math.Clamp(value, 0, 100); }
    public DateTimeOffset? ResetsAt { get; init; }
    public int? WindowMinutes { get; init; }
    public DateTimeOffset ObservedAt { get; init; }
    public QuotaDataSource Source { get; init; }
    /// Recent observations (oldest first, ≤ 60) for the sparkline.
    public List<QuotaPoint>? History { get; init; }
    /// Burn-rate projection computed from History.
    public QuotaForecast? Forecast { get; init; }

    [JsonIgnore] public double RemainingPercent => 100 - UsedPercent;

    /// After the reset passes with no newer observation we wait — never assume 100 %.
    public bool IsAwaitingUpdate(DateTimeOffset now) => ResetsAt is { } r && r <= now;

    /// How long a reading still describes the present: 30 min for windows of 5 h or less,
    /// 3 h for weekly windows. Older readings are shown grey with their age.
    [JsonIgnore] public TimeSpan FreshFor => (WindowMinutes ?? 300) <= 300 ? TimeSpan.FromMinutes(30) : TimeSpan.FromHours(3);

    public bool IsStale(DateTimeOffset now) => now - ObservedAt > FreshFor;

    /// Usable for the overall health colour: not past its reset and at most 3 × FreshFor old.
    public bool IsReliable(DateTimeOffset now) => !IsAwaitingUpdate(now) && now - ObservedAt <= FreshFor * 3;
}

public sealed record QuotaPoint(DateTimeOffset At, double Used);

public enum ForecastKind { Exhausted, ExhaustsBeforeReset, SafeUntilReset, ExhaustsAt, Idle, InsufficientData, StaleData }

/// "At the current pace, when does this window run out?" — only from real observations.
public sealed record QuotaForecast(ForecastKind Kind, double? RatePerHour = null, DateTimeOffset? ExhaustAt = null, int? BasisMinutes = null);

public sealed record AccountQuota
{
    public required string Id { get; init; }
    public ProviderFamily Family { get; init; }
    public AccountIdentity Identity { get; init; } = new();
    public List<ClientKind> Clients { get; init; } = new();
    public List<QuotaWindow> Windows { get; init; } = new();
    public DateTimeOffset? UpdatedAt { get; init; }
    public List<string> Notes { get; init; } = new();

    [JsonIgnore]
    public string DisplayTitle => Identity.MaskedEmail ?? (Identity.ShortId is { } s ? $"账号 …{s}" : Clients.Count == 0 ? Family.UsageName() : "官方账号");
}

public sealed class TokenCounts : IEquatable<TokenCounts>
{
    public long Input { get; set; }
    public long Output { get; set; }
    public long CacheWrite5m { get; set; }
    public long CacheWrite1h { get; set; }
    public long CacheRead { get; set; }
    public long Reasoning { get; set; }
    public long Requests { get; set; }

    [JsonIgnore] public long CacheWrite => CacheWrite5m + CacheWrite1h;
    [JsonIgnore] public long Total => Input + Output + CacheWrite + CacheRead;
    [JsonIgnore]
    public double? CacheHitRate { get { var p = Input + CacheWrite + CacheRead; return p > 0 ? (double)CacheRead / p : null; } }

    public static TokenCounts operator +(TokenCounts a, TokenCounts b) => new()
    {
        Input = a.Input + b.Input, Output = a.Output + b.Output, CacheWrite5m = a.CacheWrite5m + b.CacheWrite5m,
        CacheWrite1h = a.CacheWrite1h + b.CacheWrite1h, CacheRead = a.CacheRead + b.CacheRead,
        Reasoning = a.Reasoning + b.Reasoning, Requests = a.Requests + b.Requests,
    };

    public bool Equals(TokenCounts? o) => o is not null && Input == o.Input && Output == o.Output && CacheWrite5m == o.CacheWrite5m &&
        CacheWrite1h == o.CacheWrite1h && CacheRead == o.CacheRead && Reasoning == o.Reasoning && Requests == o.Requests;
    public override bool Equals(object? obj) => Equals(obj as TokenCounts);
    public override int GetHashCode() => HashCode.Combine(Input, Output, CacheWrite5m, CacheWrite1h, CacheRead, Reasoning, Requests);
}

public sealed record ModelUsage(string Model, TokenCounts Tokens, double CostUSD);
public sealed record DayUsage(string Day, TokenCounts Tokens, double CostUSD);

public sealed record UsageSummary
{
    public ProviderFamily Family { get; init; }
    public TokenCounts Today { get; init; } = new();
    public double TodayCostUSD { get; init; }
    public List<ModelUsage> TodayByModel { get; init; } = new();
    public List<string> UnpricedModels { get; init; } = new();
    public DateTimeOffset? LastEventAt { get; init; }
}

/// AverageDailyCostUSD is over ActiveDays (days that had usage).
public sealed record MonthBilling(ProviderFamily Family, string Month, List<DayUsage> Days, double TotalCostUSD,
                                  double AverageDailyCostUSD, int ActiveDays, DayUsage? PeakDay, TokenCounts Tokens);
public sealed record MonthSummary(string Month, double CostUSD, long Tokens);

public enum UsageGranularity { Hour, Day }

/// Key: "2026-12-06T14" (hour) or "2026-12-06" (day), local time.
public sealed record UsageBucket(string Key, DateTimeOffset Start, TokenCounts Tokens, double CostUSD);

/// Family is null for combined usage.
public sealed record RangeReport(ProviderFamily? Family, DateTimeOffset From, DateTimeOffset To, UsageGranularity Granularity,
                                 List<UsageBucket> Buckets, double TotalCostUSD, TokenCounts Tokens, int ActiveBuckets,
                                 double AveragePerActiveUSD, UsageBucket? Peak, List<ModelUsage> ByModel, List<string> UnpricedModels)
{
    public List<MonthSummary> RecentMonths { get; init; } = new();
}

public sealed record ApiModeInfo(ClientKind Client, AuthMode Mode, string Label, string? EndpointHost);

public sealed record FamilySnapshot
{
    public ProviderFamily Family { get; init; }
    public List<AuthState> Auth { get; init; } = new();
    public List<AccountQuota> Accounts { get; init; } = new();
    public ApiModeInfo? ApiMode { get; init; }
    public UsageSummary Usage { get; init; } = new();
    public List<string> DataNotes { get; init; } = new();
    [JsonIgnore] public bool ShowQuotaSection => Accounts.Count > 0;
}

public sealed record StatusLineSummary(List<string> InstalledConfigDirs, DateTimeOffset? LastCaptureAt, bool HelperAvailable);

public sealed record MonitorSnapshot
{
    public string Schema { get; init; } = "tokpulse.snapshot/1";
    public DateTimeOffset GeneratedAt { get; init; }
    public required FamilySnapshot Claude { get; init; }
    public required FamilySnapshot Codex { get; init; }
    public HealthLevel Health { get; init; }
    public string? HealthReason { get; init; }
    public required StatusLineSummary StatusLine { get; init; }
    public long? TodayTokens { get; init; }
    public bool? IndexingUsageSources { get; init; }
    public ClientQuotaStatus? CodexQuotaStatus { get; init; }

    public FamilySnapshot For(ProviderFamily f) => f == ProviderFamily.Claude ? Claude : Codex;
}

public static class SnapshotJson
{
    public static readonly JsonSerializerOptions Options = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DictionaryKeyPolicy = JsonNamingPolicy.CamelCase,
        WriteIndented = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.Never,
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.CamelCase) },
    };

    public static string Serialize(MonitorSnapshot s) => JsonSerializer.Serialize(s, Options);
    public static MonitorSnapshot? Deserialize(string json)
    {
        try { return JsonSerializer.Deserialize<MonitorSnapshot>(json, Options); } catch { return null; }
    }
}
