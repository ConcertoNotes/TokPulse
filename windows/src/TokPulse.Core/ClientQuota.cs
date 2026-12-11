using System.Globalization;
using System.Text;
using System.Text.Json;

namespace TokPulse.Core;

public enum ClientQuotaStatus
{
    Available, SignInRequired, ApiMode, ClientMissing, RuntimeMissing,
    UnsupportedVersion, NoQuota, Unavailable, Manual, Disabled,
}

public sealed record ClientQuotaCount(string Id, string Label, ulong? Remaining, DateTimeOffset? ResetsAt);

public sealed record ClientQuotaReading(ClientQuotaStatus Status)
{
    public IReadOnlyList<QuotaWindow> Windows { get; init; } = [];
    public IReadOnlyList<ClientQuotaCount> Counts { get; init; } = [];
    public DateTimeOffset? ObservedAt { get; init; }
    public string? Plan { get; init; }
    public bool? OrdinaryUsageAllowed { get; init; }
    public bool HasReading => Windows.Count > 0 || Counts.Count > 0;

    internal IEnumerable<DateTimeOffset> Resets => Windows.Select(w => w.ResetsAt).Concat(Counts.Select(c => c.ResetsAt)).OfType<DateTimeOffset>();

    public bool IsAwaitingUpdate(DateTimeOffset now)
        => Resets.Any(reset => reset <= now);

    public bool IsStale(DateTimeOffset now)
        => Status != ClientQuotaStatus.Available || Windows.Any(w => w.IsStale(now)) ||
           Counts.Count > 0 && now - ObservedAt > TimeSpan.FromMinutes(30);

    internal AccountQuota? HealthAccount(ProviderFamily family, DateTimeOffset now)
    {
        if (Status != ClientQuotaStatus.Available) return null;
        var windows = Windows.Where(w => !w.IsStale(now) && !w.IsAwaitingUpdate(now)).ToList();
        return windows.Count == 0 ? null : new AccountQuota
        {
            Id = "quota:" + family.StorageKey(), Family = family, Identity = new AccountIdentity { PlanLabel = Plan },
            Windows = windows, UpdatedAt = ObservedAt,
        };
    }
}

/// Owned by the engine thread. A reset advances the next read once per reset timestamp.
internal sealed class ClientQuotaPoll
{
    public ClientQuotaReading? Reading { get; private set; }
    public bool IsRunning { get; private set; }
    private DateTimeOffset? _lastAttempt;
    private int _failures;
    private bool _invalidated;
    private static readonly TimeSpan MinimumDelay = TimeSpan.FromSeconds(30);

    public DateTimeOffset? DueAt(TimeSpan interval, DateTimeOffset? recoveredAt, DateTimeOffset now)
    {
        if (IsRunning || interval <= TimeSpan.Zero) return null;
        if (_lastAttempt is not { } last) return now;
        if (_invalidated) return last + MinimumDelay;
        var retry = _failures == 0 ? interval
            : TimeSpan.FromSeconds(Math.Min(interval.TotalSeconds, 60 * Math.Pow(2, Math.Min(_failures - 1, 5))));
        var next = last + retry;
        if (Reading?.ObservedAt is { } observed)
        {
            var reset = Reading.Resets.Where(r => r > observed && r.AddSeconds(3) > last).Select(r => (DateTimeOffset?)r).Min();
            if (reset is { } time && time.AddSeconds(3) < next) next = time.AddSeconds(3);
        }
        if (recoveredAt is { } recovery && recovery > last && recovery < next) next = recovery;
        return next < last + MinimumDelay ? last + MinimumDelay : next;
    }

    public bool Begin(DateTimeOffset now, bool manual, TimeSpan interval, DateTimeOffset? recoveredAt)
    {
        if (IsRunning) return false;
        if (manual ? now < _lastAttempt + MinimumDelay : DueAt(interval, recoveredAt, now) is not { } due || due > now)
            return false;
        _lastAttempt = now;
        IsRunning = true;
        _invalidated = false;
        return true;
    }

    public void Finish(ClientQuotaReading result)
    {
        IsRunning = false;
        if (result.Status == ClientQuotaStatus.Unavailable)
        {
            _failures = Math.Min(_failures + 1, 6);
            if (Reading is { HasReading: true })
            {
                Reading = Reading with { Status = ClientQuotaStatus.Unavailable };
                return;
            }
        }
        else if (result.Status == ClientQuotaStatus.Available && result.ObservedAt is { } observed && result.Resets.Any(r => r <= observed))
            _failures = Math.Min(_failures + 1, 6);
        else _failures = 0;
        Reading = result;
    }

    public void ClearReading()
    {
        Reading = null;
        _failures = 0;
        _invalidated = true;
    }
}

public static class ClientQuotaQuery
{
    private static (string Name, string Executable, QuotaDataSource Source)? Client(ProviderFamily family) => family switch
    {
        ProviderFamily.Kimi => ("kimi", "kimi", QuotaDataSource.KimiClient),
        ProviderFamily.Gemini => ("gemini", "gemini", QuotaDataSource.GeminiClient),
        ProviderFamily.Copilot => ("copilot", "copilot", QuotaDataSource.CopilotClient),
        ProviderFamily.Antigravity => ("antigravity", "agy", QuotaDataSource.AntigravityClient),
        _ => null,
    };

    public static bool IsSupported(ProviderFamily family) => Client(family) is not null;

    private static readonly Lazy<string> Projection = new(() =>
    {
        using var resource = typeof(ClientQuotaQuery).Assembly.GetManifestResourceStream("client-quota.mjs")!;
        using var reader = new StreamReader(resource);
        return reader.ReadToEnd();
    });

    public static ClientQuotaReading Read(ProviderFamily family, string home)
    {
        if (Client(family) is not { } client) return new(ClientQuotaStatus.Manual);
        if (ProcessRunner.Locate(client.Executable, home) is not { } executable) return new(ClientQuotaStatus.ClientMissing);
        var adjacentNode = Path.Combine(Path.GetDirectoryName(executable)!, OperatingSystem.IsWindows() ? "node.exe" : "node");
        var node = File.Exists(adjacentNode) ? adjacentNode : ProcessRunner.Locate("node", home);
        if (node is null) return new(ClientQuotaStatus.RuntimeMissing);

        var environment = new Dictionary<string, string?>
        {
            ["NODE_OPTIONS"] = null,
            ["PATH"] = Path.GetDirectoryName(node) + Path.PathSeparator + Environment.GetEnvironmentVariable("PATH"),
        };
        var output = ProcessRunner.Run(node, ["--input-type=module", "-e", Projection.Value, "--", client.Name, executable],
                                       environment, home, TimeSpan.FromSeconds(14), Encoding.UTF8);
        return output is { Status: 0 }
            ? Parse(output.Value.Stdout, family, DateTimeOffset.UtcNow)
            : new(ClientQuotaStatus.Unavailable);
    }

    private sealed record Payload(string? Status, PayloadWindow[]? Windows, string? Plan);
    private sealed record PayloadWindow(string? Id, string? Label, double? UsedPercent, string? ResetAt, int? Minutes,
                                       string? RemainingCount, bool? Unlimited);
    private static readonly JsonSerializerOptions WireOptions = new(JsonSerializerDefaults.Web);

    internal static ClientQuotaReading Parse(string json, ProviderFamily family, DateTimeOffset now)
    {
        if (Client(family) is not { } client) return new(ClientQuotaStatus.Manual);
        Payload? payload;
        try { payload = JsonSerializer.Deserialize<Payload>(json, WireOptions); }
        catch (JsonException) { return new(ClientQuotaStatus.Unavailable); }
        if (!Enum.TryParse<ClientQuotaStatus>(payload?.Status, ignoreCase: true, out var status) || !Enum.IsDefined(status))
            return new(ClientQuotaStatus.Unavailable);
        if (status != ClientQuotaStatus.Available) return new(status);

        var windows = new List<QuotaWindow>();
        var counts = new List<ClientQuotaCount>();
        var seen = new HashSet<string>();
        foreach (var item in payload?.Windows ?? [])
        {
            if (item?.Id is not { Length: > 0 } id || item.Label is not { Length: > 0 } label) continue;
            var reset = DateParse.Iso(item.ResetAt);
            if (item.UsedPercent is >= 0 and <= 100 && seen.Add(id))
            {
                windows.Add(new QuotaWindow { Id = id, Label = label, UsedPercent = item.UsedPercent.Value, ResetsAt = reset,
                                               WindowMinutes = item.Minutes, ObservedAt = now, Source = client.Source });
            }
            else if (item.Unlimited == true && seen.Add(id)) counts.Add(new(id, label, null, reset));
            else if (ulong.TryParse(item.RemainingCount, NumberStyles.None, CultureInfo.InvariantCulture, out var remaining) && seen.Add(id))
                counts.Add(new(id, label, remaining, reset));
        }
        if (windows.Count == 0 && counts.Count == 0) return new(ClientQuotaStatus.NoQuota);
        return new(ClientQuotaStatus.Available) { Windows = windows, Counts = counts, Plan = payload?.Plan, ObservedAt = now };
    }
}
