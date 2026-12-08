namespace TokPulse.Core;

/// Same rules as macOS QuotaAggregator (see docs/QUOTA_PROVIDER.md): Claude Code and Claude Desktop are
/// always separate cards, each from its own source — never merged, even on the same account.
public static class QuotaAggregator
{
    public static List<AccountQuota> ClaudeAccounts(IReadOnlyList<(ClaudeAuthResult Result, List<StatusLineRecord> Captures)> code,
                                                    ClaudeDesktopSnapshot? desktop, DateTimeOffset now)
    {
        var accounts = new List<AccountQuota>();
        foreach (var (result, captures) in code)
        {
            if (result.Identity is not { } identity) continue;   // API modes never carry quota
            var dir = result.State.ConfigDirectory ?? "";
            var latest = captures.Where(c => TokPulsePaths.PathEq(c.ConfigDir, dir) && c.Windows.Count > 0).OrderByDescending(c => c.CapturedAt).FirstOrDefault();
            var idx = accounts.FindIndex(a => a.Identity.ReliablyMatches(identity));
            if (idx >= 0)
            {
                var a = accounts[idx];
                // Two config dirs logged into the same account: one quota pool, keep the freshest windows.
                var codeNotes = a.Notes.ToList();
                if (latest is not null) codeNotes.RemoveAll(n => n.StartsWith("尚无额度数据"));
                accounts[idx] = a with
                {
                    Windows = MergeWindows(a.Windows, latest?.Windows ?? new()),
                    UpdatedAt = Max(a.UpdatedAt, latest?.CapturedAt),
                    Notes = codeNotes,
                };
            }
            else
            {
                accounts.Add(new AccountQuota
                {
                    Id = "claude-code:" + (identity.AccountUuid ?? Redact.Hash(dir)), Family = ProviderFamily.Claude, Identity = identity,
                    Clients = new() { ClientKind.ClaudeCode }, Windows = latest?.Windows ?? new(), UpdatedAt = latest?.CapturedAt,
                    Notes = latest is null ? new() { "尚无额度数据：Claude Code 下次回复后，状态栏会推送 5 小时 / 每周额度" } : new(),
                });
            }
        }
        if (desktop is { } d && d.Identity is { } did && d.AuthState?.Mode == AuthMode.OfficialSubscription)
        {
            var dw = d.Windows;
            // Borrow the masked email / plan only from a Claude Code login record whose identity reliably matches.
            var match = code.Select(c => c.Result.Identity ?? c.Result.RecordIdentity).FirstOrDefault(r => r is not null && r.ReliablyMatches(did));
            var notes = new List<string>();
            if (dw.Count == 0) notes.Add("Claude Desktop 尚未在本地记录额度数据，可打开官方用量页面查看");
            else if (d.FreshnessHint(now) is { } hint) notes.Add(hint);
            accounts.Add(new AccountQuota
            {
                Id = d.AccountId ?? "claude-desktop:local", Family = ProviderFamily.Claude,
                Identity = did with { MaskedEmail = match?.MaskedEmail, PlanLabel = match?.PlanLabel },
                Clients = new() { ClientKind.ClaudeDesktop }, Windows = dw, UpdatedAt = d.LatestSample?.At, Notes = notes,
            });
        }
        return accounts;
    }

    private static DateTimeOffset? Max(DateTimeOffset? a, DateTimeOffset? b) => a is null ? b : b is null ? a : (a > b ? a : b);

    public static List<QuotaWindow> MergeWindows(IEnumerable<QuotaWindow> a, IEnumerable<QuotaWindow> b)
    {
        var byId = new Dictionary<string, QuotaWindow>();
        foreach (var w in a.Concat(b))
        {
            if (!byId.TryGetValue(w.Id, out var cur)) { byId[w.Id] = w; continue; }
            var newer = w.ObservedAt > cur.ObservedAt ? w : cur;
            var older = w.ObservedAt > cur.ObservedAt ? cur : w;
            if (newer.ResetsAt is null && older.ResetsAt is { } r && r > newer.ObservedAt) newer = newer with { ResetsAt = r };
            byId[w.Id] = newer;
        }
        return byId.Values.OrderBy(w => QuotaLabels.Order(w.Id)).ThenBy(w => w.Id, StringComparer.Ordinal).ToList();
    }

    public static (HealthLevel Level, string? Reason) Health(IEnumerable<AccountQuota> accounts, DateTimeOffset now, bool tightest = true,
                                                             double warningBelow = 30, double criticalBelow = 10)
    {
        var list = accounts.ToList();
        var candidates = list.SelectMany(a => a.Windows.Where(w => w.IsReliable(now)).Select(w => (w, a))).ToList();
        if (candidates.Count == 0)
        {
            var newest = list.SelectMany(a => a.Windows).Select(w => (DateTimeOffset?)w.ObservedAt).Max();
            if (newest is { } n) return (HealthLevel.Unknown, $"额度数据更新于{AgeText(now - n)}，状态暂不可信");
            return (HealthLevel.Unknown, list.Count == 0 ? "没有官方订阅额度（API 模式或未连接）" : "暂无可靠的额度数据");
        }
        var pick = tightest ? candidates.MinBy(c => c.w.RemainingPercent) : candidates[0];
        var level = EnumText.ForRemaining(pick.w.RemainingPercent, warningBelow, criticalBelow);
        return (level, $"{pick.a.DisplayTitle} · {pick.w.Label} 剩余 {Math.Round(pick.w.RemainingPercent)}%");
    }

    public static string AgeText(TimeSpan s) =>
        s.TotalHours < 1 ? $" {(int)s.TotalMinutes} 分钟前" : s.TotalDays < 1 ? $" {(int)s.TotalHours} 小时前" : $" {(int)s.TotalDays} 天前";
}
