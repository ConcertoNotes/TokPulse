using TokPulse.Core;
using Xunit;

namespace TokPulse.Core.Tests;

// Same expectations as macos/Tests/TokPulseCoreTests/HistoryTests.swift.
public class ForecastTests
{
    readonly DateTimeOffset now = DateTimeOffset.FromUnixTimeSeconds(1_796_500_000);
    QuotaWindow W(double used, DateTimeOffset observed, DateTimeOffset? reset, int? minutes = 300) =>
        new() { Id = "five_hour", Label = "5h", UsedPercent = used, ResetsAt = reset, WindowMinutes = minutes, ObservedAt = observed, Source = QuotaDataSource.ClaudeStatusLine };

    [Fact] public void LinearBurnRunsOutBeforeReset()
    {
        var hist = Enumerable.Range(0, 7).Select(i => new QuotaPoint(now.AddMinutes(i * 10 - 60), 20 + i * 5)).ToList();
        var f = QuotaForecaster.Forecast(W(50, now, now.AddHours(3)), hist, now);
        Assert.Equal(ForecastKind.ExhaustsBeforeReset, f.Kind);
        Assert.Equal(30, f.RatePerHour!.Value, 2);
        Assert.Equal(100 * 60, (f.ExhaustAt!.Value - now).TotalSeconds, 0);
    }

    [Fact] public void OtherKinds()
    {
        Assert.Equal(ForecastKind.SafeUntilReset, QuotaForecaster.Forecast(W(42, now, now.AddHours(1)), new[] { new QuotaPoint(now.AddHours(-1), 40) }, now).Kind);
        Assert.Equal(ForecastKind.Idle, QuotaForecaster.Forecast(W(40, now, now.AddHours(1)), new[] { new QuotaPoint(now.AddHours(-1), 40) }, now).Kind);
        Assert.Equal(ForecastKind.StaleData, QuotaForecaster.Forecast(W(40, now.AddHours(-1), now.AddHours(1)), Array.Empty<QuotaPoint>(), now).Kind);
        Assert.Equal(ForecastKind.InsufficientData, QuotaForecaster.Forecast(W(40, now, now.AddHours(1)), Array.Empty<QuotaPoint>(), now).Kind);
        Assert.Equal(ForecastKind.Exhausted, QuotaForecaster.Forecast(W(100, now, now.AddHours(1)), Array.Empty<QuotaPoint>(), now).Kind);
    }

    [Fact] public void ResetDropStartsNewSegment()
    {
        var hist = new[] { new QuotaPoint(now.AddHours(-2), 80), new QuotaPoint(now.AddMinutes(-90), 90), new QuotaPoint(now.AddHours(-1), 5), new QuotaPoint(now, 15) };
        Assert.Equal(new double[] { 5, 15 }, QuotaForecaster.CurrentSegment(hist, null, null).Select(p => p.Used));
        var f = QuotaForecaster.Forecast(W(15, now, null), hist, now);
        Assert.Equal(ForecastKind.ExhaustsAt, f.Kind);
        Assert.Equal(10, f.RatePerHour!.Value, 2);
    }

    [Fact] public void EnrichRoundTrip()
    {
        using var store = new UsageStore(null);
        var acc = new AccountQuota { Id = "a", Windows = new() { W(30, now, now.AddHours(1)) } };
        var seed = new[] { new UsageStore.QuotaSample("a", "five_hour", now.AddMinutes(-30), 10, now.AddHours(1), "ClaudeStatusLine") };
        var w = QuotaForecaster.Enrich(new() { acc }, store, seed, now)[0].Windows[0];
        Assert.Equal(new double[] { 10, 30 }, w.History!.Select(p => p.Used));
        Assert.Equal(ForecastKind.SafeUntilReset, w.Forecast!.Kind);
        Assert.Equal(40, w.Forecast.RatePerHour!.Value, 2);
    }
}

public class AlertTests
{
    readonly DateTimeOffset now = DateTimeOffset.FromUnixTimeSeconds(1_796_500_000);
    AccountQuota A(double used, DateTimeOffset? observed = null, DateTimeOffset? reset = null) => new()
    {
        Id = "acc", Identity = new AccountIdentity { MaskedEmail = "a***b@x.com" },
        Windows = new() { new QuotaWindow { Id = "five_hour", Label = "5 小时额度", UsedPercent = used, ResetsAt = reset ?? now.AddHours(1), ObservedAt = observed ?? now } },
    };

    [Fact] public void OncePerLevelPerPeriod()
    {
        var st = new Dictionary<string, string>();
        var r = QuotaAlertPlanner.Plan(new[] { A(60) }, st, now); st = r.State; Assert.Empty(r.Alerts);
        r = QuotaAlertPlanner.Plan(new[] { A(75) }, st, now); st = r.State; Assert.Equal(new[] { HealthLevel.Warning }, r.Alerts.Select(a => a.Level));
        r = QuotaAlertPlanner.Plan(new[] { A(80) }, st, now); st = r.State; Assert.Empty(r.Alerts);
        r = QuotaAlertPlanner.Plan(new[] { A(95) }, st, now); st = r.State; Assert.Equal(new[] { HealthLevel.Critical }, r.Alerts.Select(a => a.Level));
        Assert.Contains("剩余 5%", r.Alerts[0].Body);
        r = QuotaAlertPlanner.Plan(new[] { A(75, reset: now.AddSeconds(20000)) }, st, now); Assert.Single(r.Alerts);
    }

    [Fact] public void StaleNeverNotifies()
    {
        Assert.Empty(QuotaAlertPlanner.Plan(new[] { A(95, now.AddHours(-2)) }, new Dictionary<string, string>(), now).Alerts);
        Assert.Empty(QuotaAlertPlanner.Plan(new[] { A(95, now.AddMinutes(-10), now.AddMinutes(-1)) }, new Dictionary<string, string>(), now).Alerts);
    }
}

public class RangeTests
{
    [Fact] public void CombinedUsageAndRecentActivityUseTheSameLocalDay()
    {
        using var store = new UsageStore(null);
        var tz = TimeZoneInfo.CreateCustomTimeZone("UTC+8", TimeSpan.FromHours(8), "UTC+8", "UTC+8");
        var now = new DateTimeOffset(2026, 12, 11, 12, 0, 0, TimeSpan.FromHours(8));
        var claude = new TokenCounts { Input = 1_000_000, Requests = 1 };
        var codex = new TokenCounts { CacheRead = 900, Output = 100, Reasoning = 60, Requests = 1 };
        store.Commit(new[]
        {
            new UsageEvent { DedupHash = 1, Timestamp = now.AddHours(-2), Family = ProviderFamily.Claude, Model = "claude-opus-5-5", Tokens = claude },
            new UsageEvent { DedupHash = 2, Timestamp = now.AddHours(-1), Family = ProviderFamily.Codex, Model = "fixture-unpriced", Tokens = codex },
        }, null);
        var query = new UsageQuery(store, PricingTable.Bundled, tz);
        var combined = query.Range(null, now, now, UsageGranularity.Day);
        Assert.Equal(claude + codex, combined.Tokens);
        Assert.Equal(1_001_000, combined.Tokens.Total);
        Assert.Equal(4, combined.TotalCostUSD, 9);
        Assert.Equal(new[] { "fixture-unpriced" }, combined.UnpricedModels);
        Assert.Equal(codex, query.Range(ProviderFamily.Codex, now, now, UsageGranularity.Day).Tokens);
        Assert.Equal(1_001_000, query.MonthSummaries(null, now).First().Tokens);
        var activity = query.RecentActivity(null, now);
        Assert.Equal("2026-09-14", activity[0].Key);
        Assert.Equal("2026-12-11", activity[^1].Key);
        Assert.Equal(combined.Tokens, activity[^1].Tokens);
        Assert.Single(activity, day => day.Tokens.Total > 0);
    }

    [Fact] public void RepeatedLocalHourKeepsBothBuckets()
    {
        using var store = new UsageStore(null);
        var tz = TimeZoneInfo.FindSystemTimeZoneById(OperatingSystem.IsWindows() ? "Pacific Standard Time" : "America/Los_Angeles");
        var start = new DateTimeOffset(2026, 11, 1, 7, 0, 0, TimeSpan.Zero);
        var tokens = new TokenCounts { Input = 1_000_000 };
        store.Commit(new[]
        {
            new UsageEvent { DedupHash = 1, Timestamp = start.AddSeconds(3700), Family = ProviderFamily.Claude, Model = "claude-opus-5-5", Tokens = tokens },
            new UsageEvent { DedupHash = 2, Timestamp = start.AddSeconds(7300), Family = ProviderFamily.Claude, Model = "claude-opus-5-5", Tokens = tokens },
        }, null);
        var query = new UsageQuery(store, PricingTable.Bundled, tz);
        var report = query.Range(ProviderFamily.Claude, start, start.AddHours(25), UsageGranularity.Hour);
        Assert.Equal(25, report.Buckets.Count);
        Assert.Equal(2, report.ActiveBuckets);
        Assert.Equal(report.Buckets[1].Key, report.Buckets[2].Key);
        Assert.NotEqual(report.Buckets[1].Start, report.Buckets[2].Start);
        Assert.Equal(new long[] { 1_000_000, 1_000_000 }, report.Buckets.Where(bucket => bucket.Tokens.Input > 0).Select(bucket => bucket.Tokens.Input));
        Assert.Equal(8, report.TotalCostUSD, 9);
    }

    [Fact] public void HourlyAndDailyBuckets()
    {
        using var store = new UsageStore(null);
        var tz = TimeZoneInfo.CreateCustomTimeZone("UTC+8", TimeSpan.FromHours(8), "UTC+8", "UTC+8");
        var day = new DateTimeOffset(2026, 12, 6, 0, 0, 0, TimeSpan.FromHours(8));
        TokenCounts T() => new() { Input = 1_000_000, Requests = 1 };
        store.Commit(new[]
        {
            new UsageEvent { DedupHash = 1, Timestamp = day.AddHours(9).AddMinutes(1), Family = ProviderFamily.Claude, Model = "claude-opus-5-5", Tokens = T() },
            new UsageEvent { DedupHash = 2, Timestamp = day.AddHours(9).AddMinutes(2), Family = ProviderFamily.Claude, Model = "claude-opus-5-5", Tokens = T() },
            new UsageEvent { DedupHash = 3, Timestamp = day.AddDays(-1).AddHours(1), Family = ProviderFamily.Claude, Model = "claude-sonnet-5-5", Tokens = T() },
        }, null);
        var q = new UsageQuery(store, PricingTable.Bundled, tz);
        var h = q.Range(ProviderFamily.Claude, day, day.AddDays(1), UsageGranularity.Hour);
        Assert.Equal(24, h.Buckets.Count);
        Assert.Equal(2_000_000, h.Buckets[9].Tokens.Input);
        Assert.Equal("2026-12-06T09", h.Buckets[9].Key);
        Assert.Equal(8.0, h.TotalCostUSD, 9);
        var d = q.Range(ProviderFamily.Claude, day.AddDays(-6), day.AddDays(1), UsageGranularity.Day);
        Assert.Equal(7, d.Buckets.Count);
        Assert.Equal(2, d.ActiveBuckets);
        Assert.Equal(new[] { "opus-5-5", "sonnet-5-5" }, d.ByModel.Select(m => m.Model));
        Assert.Equal(5.0, d.AveragePerActiveUSD, 9);
    }
}
