namespace TokPulse.Core;

/// Same algorithm as macOS QuotaForecaster (see docs/QUOTA_PROVIDER.md §7). Real observations only.
public static class QuotaForecaster
{
    private sealed record Profile(TimeSpan Lookback, TimeSpan MinSpan, TimeSpan StaleAfter, TimeSpan HistorySpan);

    private static Profile ProfileFor(string id, int? minutes)
    {
        var m = minutes ?? QuotaLabels.ClaudeMinutes(id) ?? 300;
        return m <= 600
            ? new Profile(TimeSpan.FromMinutes(90), TimeSpan.FromMinutes(10), TimeSpan.FromMinutes(30), TimeSpan.FromMinutes(m))
            : new Profile(TimeSpan.FromHours(24), TimeSpan.FromHours(1), TimeSpan.FromHours(6), TimeSpan.FromDays(7));
    }

    /// After `resetsAt - window` when known; otherwise after the last drop of ≥ 5 points (a reset).
    public static List<QuotaPoint> CurrentSegment(IEnumerable<QuotaPoint> points, DateTimeOffset? resetsAt, int? windowMinutes)
    {
        var sorted = points.OrderBy(p => p.At).ToList();
        if (resetsAt is { } r && windowMinutes is { } m)
        {
            var start = r.AddMinutes(-m);
            return sorted.Where(p => p.At >= start && p.At <= r).ToList();
        }
        int startIndex = 0;
        for (int i = 1; i < sorted.Count; i++) if (sorted[i].Used < sorted[i - 1].Used - 5) startIndex = i;
        return sorted.Skip(startIndex).ToList();
    }

    public static QuotaForecast Forecast(QuotaWindow w, IReadOnlyList<QuotaPoint> history, DateTimeOffset now)
    {
        var p = ProfileFor(w.Id, w.WindowMinutes);
        var pts = history.ToList();
        if (!pts.Any(x => Math.Abs((x.At - w.ObservedAt).TotalSeconds) < 1)) pts.Add(new QuotaPoint(w.ObservedAt, w.UsedPercent));
        var seg = CurrentSegment(pts, w.ResetsAt, w.WindowMinutes);
        if (seg.Count == 0) return new QuotaForecast(ForecastKind.InsufficientData);
        var last = seg[^1];
        if (last.Used >= 99.5) return new QuotaForecast(ForecastKind.Exhausted, ExhaustAt: last.At);
        if (now - last.At > p.StaleAfter || w.IsAwaitingUpdate(now)) return new QuotaForecast(ForecastKind.StaleData);
        var recent = seg.Where(x => last.At - x.At <= p.Lookback).ToList();
        if (recent.Count < 2 || last.At - recent[0].At < p.MinSpan) return new QuotaForecast(ForecastKind.InsufficientData);
        var xs = recent.Select(x => (x.At - recent[0].At).TotalHours).ToArray();
        var ys = recent.Select(x => x.Used).ToArray();
        double mx = xs.Average(), my = ys.Average(), num = 0, den = 0;
        for (int i = 0; i < xs.Length; i++) { num += (xs[i] - mx) * (ys[i] - my); den += (xs[i] - mx) * (xs[i] - mx); }
        var basis = (int)(last.At - recent[0].At).TotalMinutes;
        if (den <= 0) return new QuotaForecast(ForecastKind.InsufficientData);
        var slope = num / den;
        if (slope < 0.05) return new QuotaForecast(ForecastKind.Idle, Math.Max(0, slope), null, basis);
        var eta = last.At.AddHours((100 - last.Used) / slope);
        if (w.ResetsAt is { } reset)
            return new QuotaForecast(eta < reset ? ForecastKind.ExhaustsBeforeReset : ForecastKind.SafeUntilReset, slope, eta, basis);
        return new QuotaForecast(ForecastKind.ExhaustsAt, slope, eta, basis);
    }

    public static List<QuotaPoint> Downsample(List<QuotaPoint> points, int limit = 60)
    {
        if (points.Count <= limit) return points;
        var step = (double)(points.Count - 1) / (limit - 1);
        return Enumerable.Range(0, limit).Select(i => points[(int)Math.Round(i * step)]).ToList();
    }

    public static List<AccountQuota> Enrich(List<AccountQuota> accounts, UsageStore? store, IEnumerable<UsageStore.QuotaSample>? extra, DateTimeOffset now)
    {
        var samples = (extra ?? Enumerable.Empty<UsageStore.QuotaSample>()).ToList();
        foreach (var a in accounts)
            foreach (var w in a.Windows)
                samples.Add(new UsageStore.QuotaSample(a.Id, w.Id, w.ObservedAt, w.UsedPercent, w.ResetsAt, w.Source.ToString()));
        store?.RecordQuota(samples);
        return accounts.Select(a => a with
        {
            Windows = a.Windows.Select(w =>
            {
                var p = ProfileFor(w.Id, w.WindowMinutes);
                var hist = (store?.QuotaHistory(a.Id, w.Id, now - p.HistorySpan) ?? new()).Select(s => new QuotaPoint(s.At, s.Used)).ToList();
                return w with { History = Downsample(hist), Forecast = Forecast(w, hist, now) };
            }).ToList(),
        }).ToList();
    }
}

public sealed record QuotaAlert(string Key, HealthLevel Level, string Title, string Body);

/// Once per level (amber, red) per window per reset period, from reliable data only.
public static class QuotaAlertPlanner
{
    public static (List<QuotaAlert> Alerts, Dictionary<string, string> State) Plan(IEnumerable<AccountQuota> accounts, IReadOnlyDictionary<string, string> previous,
                                                                                   DateTimeOffset now, double warningBelow = 30, double criticalBelow = 10)
    {
        var state = new Dictionary<string, string>(previous);
        var alerts = new List<QuotaAlert>();
        foreach (var a in accounts)
            foreach (var w in a.Windows.Where(w => !w.IsAwaitingUpdate(now) && now - w.ObservedAt < TimeSpan.FromHours(1)))
            {
                var level = EnumText.ForRemaining(w.RemainingPercent, warningBelow, criticalBelow);
                if (level is not (HealthLevel.Warning or HealthLevel.Critical)) continue;
                var period = w.ResetsAt?.ToUnixTimeSeconds().ToString() ?? now.ToString("yyyy-MM-dd");
                var key = $"{a.Id}|{w.Id}|{period}";
                var before = state.TryGetValue(key, out var b) && Enum.TryParse<HealthLevel>(b, true, out var bl) ? bl : HealthLevel.Unknown;
                if (level <= before) continue;
                state[key] = level.ToString().ToLowerInvariant();
                var body = $"{a.DisplayTitle} · {w.Label}剩余 {Math.Round(w.RemainingPercent)}%";
                if (w.ResetsAt is { } r) body += $"，{Relative(r, now)}重置";
                if (w.Forecast is { Kind: ForecastKind.ExhaustsBeforeReset, ExhaustAt: { } eta }) body += $"。按当前速度约 {Relative(eta, now)}用完";
                alerts.Add(new QuotaAlert(key, level, level == HealthLevel.Critical ? "额度即将耗尽" : "额度偏低", body));
            }
        if (state.Count > 300) state = state.OrderByDescending(kv => kv.Key, StringComparer.Ordinal).Take(200).ToDictionary(kv => kv.Key, kv => kv.Value);
        return (alerts, state);
    }

    public static string Relative(DateTimeOffset d, DateTimeOffset now)
    {
        var s = (int)(d - now).TotalSeconds;
        if (s <= 60) return "即将";
        int h = s / 3600, m = s % 3600 / 60;
        return h >= 24 ? $"{h / 24} 天 {h % 24} 小时后" : h > 0 ? $"{h} 小时 {m} 分后" : $"{m} 分钟后";
    }
}
