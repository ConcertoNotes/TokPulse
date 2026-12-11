using System.Text.Json.Nodes;
using TokPulse.Core;
using Xunit;

namespace TokPulse.Core.Tests;

public sealed class ClientQuotaTests
{
    [Fact]
    public void PollRetriesAfterResetAndRecoveryWithoutOverlappingReads()
    {
        var now = DateTimeOffset.FromUnixTimeSeconds(1_797_000_000);
        var reset = now.AddSeconds(80);
        var interval = TimeSpan.FromMinutes(5);
        var poll = new ClientQuotaPoll();
        Assert.Null(poll.DueAt(TimeSpan.Zero, null, now));
        Assert.True(poll.Begin(now, false, interval, null));
        Assert.False(poll.Begin(now.AddSeconds(40), true, interval, null));
        var window = new QuotaWindow { Id = "5h", Label = "5 小时", UsedPercent = 90.5, ResetsAt = reset,
                                       WindowMinutes = 300, ObservedAt = now.AddSeconds(1), Source = QuotaDataSource.KimiClient };
        poll.Finish(new(ClientQuotaStatus.Available) { Windows = [window], ObservedAt = window.ObservedAt });
        Assert.Equal(reset.AddSeconds(3), poll.DueAt(interval, null, now.AddSeconds(2)));
        Assert.Equal(now.AddSeconds(30), poll.DueAt(interval, now.AddSeconds(10), now.AddSeconds(10)));
        Assert.True(poll.Begin(reset.AddSeconds(3), false, interval, null));
        poll.Finish(new(ClientQuotaStatus.Unavailable));
        var cached = Assert.IsType<ClientQuotaReading>(poll.Reading);
        Assert.Equal(ClientQuotaStatus.Unavailable, cached.Status);
        Assert.Equal(window.ObservedAt, cached.ObservedAt);
        Assert.Same(window, Assert.Single(cached.Windows));
        Assert.True(cached.IsAwaitingUpdate(reset.AddSeconds(4)));
        Assert.Null(cached.HealthAccount(ProviderFamily.Kimi, now.AddSeconds(20)));
        Assert.Equal(reset.AddSeconds(63), poll.DueAt(interval, null, reset.AddSeconds(4)));
        Assert.True(poll.Begin(reset.AddSeconds(63), false, interval, null));
        poll.Finish(new(ClientQuotaStatus.SignInRequired));
        Assert.False(Assert.IsType<ClientQuotaReading>(poll.Reading).HasReading);
    }

    [Fact]
    public void CodexKeepsPoolsDistinctAndMarksOldResetAsWaiting()
    {
        var now = DateTimeOffset.FromUnixTimeSeconds(1_797_000_000);
        var payload = JsonNode.Parse("""
        {
          "rateLimits": {"limitId": "codex", "primary": {"usedPercent": 91}},
          "rateLimitsByLimitId": {
            "codex": {"planType": "plus", "primary": {"usedPercent": 80, "windowDurationMins": 300, "resetsAt": 1796999999}},
            "extra": {"limitName": "Extra Model", "primary": {"usedPercent": 45, "windowDurationMins": 300}}
          }
        }
        """)!.AsObject();

        var result = CodexAppServer.RateLimits(payload, now);
        Assert.Equal("plus", result.Plan);
        Assert.Equal(new[] { "primary", "extra:primary" }, result.Windows.Select(w => w.Id));
        Assert.Equal(new[] { 80.0, 45.0 }, result.Windows.Select(w => w.UsedPercent));
        Assert.True(result.Windows[0].IsAwaitingUpdate(now));
    }
}
