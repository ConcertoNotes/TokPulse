using System.Collections.Concurrent;
using System.Text.Json;

namespace TokPulse.Core;

public sealed class AppSettings
{
    public bool HealthUsesTightestWindow { get; set; } = true;
    public double WarningBelowPercent { get; set; } = 30;
    public double CriticalBelowPercent { get; set; } = 10;
    public bool CodexLiveQuery { get; set; } = true;
    public ProviderFamily SelectedFamily { get; set; } = ProviderFamily.Claude;
    public string? SelectedClaudeAccountId { get; set; }
    public double PetSize { get; set; } = 48;            // DIP, 40–64
    public double? PetX { get; set; }
    public double? PetY { get; set; }
    public bool PetHidden { get; set; }
    public bool HideInFullscreen { get; set; } = true;
    /// Background refresh for active quota queries and local file checks; 0 = manual only.
    public int RefreshIntervalMinutes { get; set; } = 5;
    public bool LowQuotaNotifications { get; set; } = true;
    public string? LastOfferedUpdateVersion { get; set; }
    /// Claude Code config dirs where the user switched the status line integration off.
    /// Everywhere else it is installed automatically (default on). Replaced, never mutated, so the
    /// engine thread can read it safely.
    public List<string> StatusLineOptOut { get; set; } = new();
    public static readonly int[] RefreshChoices = { 0, 2, 5, 15, 30 };

    public static AppSettings Load(string path)
    {
        try { return File.Exists(path) ? JsonSerializer.Deserialize<AppSettings>(File.ReadAllText(path), SnapshotJson.Options) ?? new() : new(); }
        catch { return new(); }
    }
    public void Save(string path) { try { Json.WriteAtomically(path, JsonSerializer.Serialize(this, SnapshotJson.Options)); } catch { } }
}

/// Detection, ingestion and scheduling on one dedicated background thread (same policy as macOS EngineWorker):
/// event driven (FileSystemWatcher), 5-minute heartbeat, 30 s manual throttle, exponential back-off, offline/sleep pause.
public sealed class EngineWorker : IDisposable
{
    public TokPulsePaths Paths { get; }
    public string? HelperPath { get; }
    public AppSettings Settings { get; set; }
    private volatile bool _online = true;
    public bool Online => _online;
    public event Action<MonitorSnapshot>? SnapshotChanged;
    public event Action<Dictionary<ProviderFamily, ClientQuotaReading>, HashSet<ProviderFamily>>? ClientQuotasChanged;
    public event Action<List<QuotaAlert>>? Alerts;
    private DateTimeOffset? _lastDesktopSeeded;
    private Dictionary<string, string>? _alertState;
    private int _timerMinutes = -1;

    private readonly PricingTable _pricing = PricingTable.Bundled;
    private readonly BlockingCollection<Action> _queue = new();
    private readonly Thread _thread;
    private UsageStore? _store;
    private UsageIngestor? _ingestor;
    private ClientUsageIngestor? _clientUsage;
    private readonly List<FileSystemWatcher> _watchers = new();
    private readonly HashSet<string> _watchedDirectories = new(StringComparer.OrdinalIgnoreCase);
    private readonly CancellationTokenSource _clientScanStop = new();
    private Task? _clientScan;
    private bool _clientScanRunning, _clientScanPending, _clientHistoryChanged;
    private bool _clientScanFinished;
    private DateTimeOffset? _lastClientScan;
    private readonly List<Action> _clientScanCompletions = new();
    private Timer? _heartbeat;
    private bool _paused;
    private List<(ClaudeAuthResult Result, string Dir)> _claude = new();
    private static readonly ProviderFamily[] PolledFamilies =
        [ProviderFamily.Codex, ProviderFamily.Kimi, ProviderFamily.Gemini, ProviderFamily.Copilot, ProviderFamily.Antigravity];
    private readonly Dictionary<ProviderFamily, ClientQuotaPoll> _quotaPolls = new();
    private readonly TaskFactory _quotaTasks = new(new ConcurrentExclusiveSchedulerPair(TaskScheduler.Default, 2).ConcurrentScheduler);
    private Timer? _quotaTimer;
    private DateTimeOffset? _quotaRecoveredAt, _codexLogSince;
    private DateTime? _codexAuthStamp;
    private bool _codexPollRestartNeeded;
    private CodexAccount? _codexAccount;
    private DateTimeOffset? _lastAuthRun;
    private readonly HashSet<string> _pendingChanged = new();
    private bool _ingestScheduled, _authScheduled, _recomputeScheduled;
    private readonly Dictionary<string, DateTime> _stamps = new();
    private string? _claudeExe;
    private bool _initialScanDone;
    /// Only the app (Start) applies the default-on status line policy — not the CLI or tests calling Bootstrap.
    private volatile bool _autoInstallStatusLine;
    private volatile Dictionary<string, string> _statusLineErrors = new();
    public MonitorSnapshot? Last { get; private set; }

    public EngineWorker(TokPulsePaths paths, string? helperPath, AppSettings settings)
    {
        Paths = paths; HelperPath = helperPath; Settings = settings;
        _thread = new Thread(Loop) { IsBackground = true, Name = "TokPulse.Engine", Priority = ThreadPriority.BelowNormal };
    }

    private void Loop() { foreach (var a in _queue.GetConsumingEnumerable()) { try { a(); } catch { /* keep the worker alive */ } } }
    private void Post(Action a)
    {
        try { if (!_queue.IsAddingCompleted) _queue.Add(a); }
        catch (InvalidOperationException) when (_queue.IsAddingCompleted) { }
    }
    private void PostAfter(TimeSpan d, Action a) => _ = Task.Delay(d).ContinueWith(_ => Post(a));

    public void Start()
    {
        _autoInstallStatusLine = true;
        _thread.Start();
        Post(() => { Bootstrap(); StartWatching(); StartTimer(); PollQuotas(); });
    }

    /// Synchronous setup + first snapshot (CLI and tests can call this directly, without Start()).
    public MonitorSnapshot Bootstrap(string? dbPath = null)
    {
        Paths.EnsureDirectories();
        _claudeExe = ProcessRunner.Locate("claude", Paths.Home);
        _store = new UsageStore(dbPath ?? Paths.DatabaseFile);
        _ingestor = new UsageIngestor(_store, _pricing);
        _clientUsage = new ClientUsageIngestor(_store, _pricing, Paths.Home);
        DetectAuth(true);
        Recompute();
        _ingestor.Scan(Roots());
        if (_autoInstallStatusLine) ScanClientUsage();
        else _clientUsage.Scan();
        _initialScanDone = true;
        if (!_autoInstallStatusLine && Settings.CodexLiveQuery && QuotaInterval > TimeSpan.Zero)
        {
            var (reading, account) = ReadCodexQuota(Paths.Home, CodexHome);
            _quotaPolls[ProviderFamily.Codex] = new ClientQuotaPoll();
            _quotaPolls[ProviderFamily.Codex].Finish(reading);
            _codexAccount = account;
        }
        return Recompute();
    }

    private TimeSpan HeartbeatPeriod => TimeSpan.FromMinutes(Settings.RefreshIntervalMinutes <= 0 ? 15 : Settings.RefreshIntervalMinutes);
    private TimeSpan QuotaInterval => TimeSpan.FromMinutes(Settings.RefreshIntervalMinutes);

    private void StartTimer()
    {
        _heartbeat?.Dispose();
        _timerMinutes = Settings.RefreshIntervalMinutes;
        _heartbeat = new Timer(_ => Post(Heartbeat), null, _paused ? Timeout.InfiniteTimeSpan : HeartbeatPeriod, HeartbeatPeriod);
    }

    /// Call after Settings changed (re-arms the heartbeat when the interval changed).
    public void SettingsChanged() => Post(() =>
    {
        if (_heartbeat is not null && _timerMinutes != Settings.RefreshIntervalMinutes) StartTimer();
        if (!Settings.CodexLiveQuery)
        {
            if (_quotaPolls.TryGetValue(ProviderFamily.Codex, out var poll)) poll.ClearReading();
            _codexAccount = null;
            PublishQuotas();
        }
        PollQuotas();
        ScheduleRecompute();
    });

    public void Range(ProviderFamily? f, DateTimeOffset from, DateTimeOffset to, UsageGranularity g, Action<RangeReport?> done,
                      bool includeMonthSummaries = false) => Post(() =>
    {
        if (_store is null) { done(null); return; }
        var query = new UsageQuery(_store, _pricing);
        var report = query.Range(f, from, to, g);
        if (includeMonthSummaries) report = report with { RecentMonths = query.MonthSummaries(f, DateTimeOffset.UtcNow) };
        done(report);
    });

    public void RecentActivity(ProviderFamily? family, Action<List<UsageBucket>> done) => Post(() =>
        done(_store is null ? new() : new UsageQuery(_store, _pricing).RecentActivity(family, DateTimeOffset.UtcNow)));

    public void Pause() => Post(() => {
        _paused = true;
        _heartbeat?.Change(Timeout.Infinite, Timeout.Infinite);
        ArmQuotaTimer();
    });
    public void Resume() => Post(() =>
    {
        PostAfter(TimeSpan.FromSeconds(3), () =>
        {
            if (!_paused) return;
            _paused = false;
            _heartbeat?.Change(HeartbeatPeriod, HeartbeatPeriod);
            DetectAuth(true);
            _ingestor?.Scan(Roots());
            ScanClientUsage();
            _quotaRecoveredAt = DateTimeOffset.UtcNow;
            PollQuotas();
            Recompute();
        });
    });

    public void NetworkChanged(bool online) => Post(() =>
    {
        if (Online == online) return;
        _online = online;
        if (online) _quotaRecoveredAt = DateTimeOffset.UtcNow;
        PollQuotas();
    });

    public void PanelWillOpen() => Post(() =>
    {
        CheckPolledFiles();
        if (_lastClientScan is null || DateTimeOffset.UtcNow - _lastClientScan.Value >= TimeSpan.FromSeconds(30)) ScanClientUsage();
        PollQuotas();
        Recompute();
    });
    public void PanelDidClose() => Post(() => _store?.ShrinkMemory());
    public void ManualRefresh(Action done) => Post(() =>
    {
        DetectAuth(true);
        _ingestor?.Scan(Roots());
        PollQuotas(manual: true);
        Recompute();
        ScanClientUsage(done);
    });
    public void RefreshClientQuota(ProviderFamily family) => Post(() => PollQuotas(manual: true, family: family));
    public void ScheduleRecompute() => Post(() =>
    {
        if (_recomputeScheduled) return;
        _recomputeScheduled = true;
        PostAfter(TimeSpan.FromMilliseconds(200), () => { _recomputeScheduled = false; Recompute(); });
    });

    public void Billing(ProviderFamily f, string month, Action<MonthBilling?, List<MonthSummary>> done) => Post(() =>
    {
        if (_store is null) { done(null, new()); return; }
        var q = new UsageQuery(_store, _pricing);
        var now = DateTimeOffset.UtcNow;
        done(q.Billing(f, month, now), q.MonthSummaries(f, now));
    });

    public void ConfigDirs(Action<List<string>> done) => Post(() => done(Dirs()));

    public void ImportCursor(string file, Action<string> done) => Post(() =>
    {
        if (_clientUsage is null) { done("暂时无法读取本地用量数据库"); return; }
        try
        {
            int added = _clientUsage.ImportCursor(file);
            if (added > 0) Recompute();
            done(added > 0 ? $"已导入 {added} 条 Cursor 记录" : "这些记录已导入");
        }
        catch (FormatException error) { done(error.Message); }
        catch { done("导入失败，无法保存 Cursor 用量"); }
    });

    private List<string> Dirs() => _claude.Count == 0 ? new() { Paths.DefaultClaudeConfigDir } : _claude.Select(c => c.Dir).ToList();

    private string CodexHome => Environment.GetEnvironmentVariable("CODEX_HOME") is { Length: > 0 } h ? h : Paths.DefaultCodexHome;
    private List<UsageIngestor.Root> Roots() => UsageIngestor.DefaultRoots(Paths, Dirs(), CodexHome);

    private void Heartbeat()
    {
        if (_paused) return;
        CheckPolledFiles();
        ScanClientUsage();
        DetectAuth(false);
        Recompute();
    }

    private void StartWatching()
    {
        foreach (var dir in Dirs().Append(CodexHome).Append(Paths.StatusLineDir).Concat(_clientUsage?.WatchDirectories ?? []))
        {
            if (!Directory.Exists(dir) || _watchedDirectories.Contains(dir)) continue;
            try
            {
                var w = new FileSystemWatcher(dir) { IncludeSubdirectories = true, InternalBufferSize = 64 * 1024,
                                                     NotifyFilter = NotifyFilters.FileName | NotifyFilters.LastWrite | NotifyFilters.Size };
                w.Changed += (_, e) => OnFs(e.FullPath); w.Created += (_, e) => OnFs(e.FullPath); w.Renamed += (_, e) => OnFs(e.FullPath);
                w.Error += (_, _) => Post(() => { _ingestor?.Scan(Roots()); ScanClientUsage(); Recompute(); });
                w.EnableRaisingEvents = true;
                _watchers.Add(w);
                _watchedDirectories.Add(dir);
            }
            catch { }
        }
    }

    private void ScanClientUsage(Action? completion = null)
    {
        if (_clientUsage is not { } source || _clientScanStop.IsCancellationRequested) { completion?.Invoke(); return; }
        if (completion is not null) _clientScanCompletions.Add(completion);
        if (_clientScanRunning) { _clientScanPending = true; return; }
        _clientScanRunning = true;
        _lastClientScan = DateTimeOffset.UtcNow;
        var stop = _clientScanStop.Token;
        _clientScan = Task.Run(() =>
        {
            var added = 0;
            try { added = source.Scan(stop); }
            finally
            {
                if (!stop.IsCancellationRequested) Post(() =>
                {
                    _clientScanRunning = false;
                    StartWatching();
                    var first = !_clientScanFinished;
                    _clientScanFinished = true;
                    if (added > 0 || first) Recompute();
                    if (_clientScanPending)
                    {
                        _clientScanPending = false;
                        ScanClientUsage();
                    }
                    else
                    {
                        var complete = _clientScanCompletions.ToArray();
                        _clientScanCompletions.Clear();
                        foreach (var callback in complete) callback();
                    }
                });
            }
        });
    }

    private void OnFs(string path) => Post(() =>
    {
        bool clientFile = _clientUsage?.ChangedHistory(path) == true;
        if (clientFile || path.EndsWith(".jsonl", StringComparison.OrdinalIgnoreCase))
        {
            if (clientFile) _clientHistoryChanged = true;
            else _pendingChanged.Add(path);
            if (!_ingestScheduled)
            {
                _ingestScheduled = true;
                PostAfter(TimeSpan.FromSeconds(1.5), () =>
                {
                    _ingestScheduled = false;
                    var changed = _pendingChanged.ToList(); _pendingChanged.Clear();
                    _ingestor?.IngestChanged(changed, Roots());
                    if (_clientHistoryChanged) { _clientHistoryChanged = false; ScanClientUsage(); }
                    Recompute();
                });
            }
            return;
        }
        if (path.StartsWith(Paths.StatusLineDir, StringComparison.OrdinalIgnoreCase)) { ScheduleRecompute(); return; }
        var name = Path.GetFileName(path);
        if (name is "settings.json" or "settings.local.json" or ".credentials.json" or "auth.json" or "config.toml" or ".claude.json") ScheduleAuth();
    });

    private void CheckPolledFiles()
    {
        var files = new[] { Path.Combine(Paths.Home, ".claude.json"), Path.Combine(Paths.ClaudeDesktopDir, "config.json"),
                            Path.Combine(Paths.ClaudeDesktopDir, "plan-usage-history.json"), Paths.ManagedClaudeSettings };
        var changed = false;
        foreach (var f in files)
        {
            var m = File.Exists(f) ? File.GetLastWriteTimeUtc(f) : DateTime.MinValue;
            if (_stamps.TryGetValue(f, out var old) && old != m) changed = true;
            _stamps[f] = m;
        }
        if (changed) { DetectAuth(false); Recompute(); }
    }

    private void ScheduleAuth()
    {
        if (_authScheduled) return;
        _authScheduled = true;
        PostAfter(TimeSpan.FromSeconds(2), () => { _authScheduled = false; DetectAuth(false); Recompute(); });
    }

    private void DetectAuth(bool force)
    {
        if (!force && _lastAuthRun is { } l && DateTimeOffset.UtcNow - l < TimeSpan.FromSeconds(10)) return;
        _lastAuthRun = DateTimeOffset.UtcNow;
        var col = new ClaudeAuthCollector(Paths, _claudeExe);
        var sessions = StatusLineReader.Records(Paths.StatusLineDir, DateTimeOffset.UtcNow);
        var shell = ShellProfileScan.Scan(Paths.Home);
        _claude = col.ConfigDirectories(sessions, shell).Select(dir => (ClaudeAuthResolver.Resolve(new ClaudeAuthInputs
        {
            ConfigDir = dir, Cli = col.RunCli(dir), CliAvailable = _claudeExe is not null, Settings = col.SettingsEvidence(dir),
            Account = ClaudeOAuthAccount.Load(Paths.ClaudeGlobalState(dir)), ProjectOverrides = col.ProjectOverrides(dir),
            ShellOverrides = shell.OverriddenVars, Sessions = sessions,
        }), dir)).ToList();
        EnsureStatusLines();
    }

    /// Default-on status line integration for every detected Claude Code config dir.
    /// Idempotent: once installed this is a few reads and writes nothing.
    private void EnsureStatusLines()
    {
        if (!_autoInstallStatusLine || HelperPath is null) return;
        var optedOut = new HashSet<string>(Settings.StatusLineOptOut ?? new(), StringComparer.OrdinalIgnoreCase);
        _statusLineErrors = new StatusLineInstaller(Paths, HelperPath).EnsureDefault(Dirs(), optedOut);
    }

    /// Last automatic-install error for a config dir, if any.
    public string? StatusLineError(string dir) => _statusLineErrors.TryGetValue(dir, out var e) ? e : null;

    /// Settings switch. Turning it off restores the original status line and remembers the choice so the
    /// default-on policy does not reinstall it. Caller saves Settings afterwards (App.ApplySettings).
    public void SetStatusLine(bool enabled, string dir)
    {
        if (HelperPath is null) return;
        var inst = new StatusLineInstaller(Paths, HelperPath);
        var optOut = (Settings.StatusLineOptOut ?? new()).Where(d => !TokPulsePaths.PathEq(d, dir)).ToList();
        if (enabled) inst.Install(dir);
        else { inst.Uninstall(dir); optOut.Add(dir); }
        Settings.StatusLineOptOut = optOut;
        ScheduleRecompute();
    }

    private void PollQuotas(bool manual = false, ProviderFamily? family = null)
    {
        try
        {
            if (_paused || !Online) return;
            var now = DateTimeOffset.UtcNow;
            bool changed = false;
            foreach (var source in PolledFamilies)
            {
                if ((family is not null && source != family) || (source == ProviderFamily.Codex && !Settings.CodexLiveQuery)) continue;
                if (!_quotaPolls.TryGetValue(source, out var poll)) _quotaPolls[source] = poll = new ClientQuotaPoll();
                if (!poll.Begin(now, manual, QuotaInterval, _quotaRecoveredAt)) continue;
                changed = true;
                var authStamp = _codexAuthStamp;
                _ = _quotaTasks.StartNew(() =>
                {
                    ClientQuotaReading reading;
                    CodexAccount? account = null;
                    try
                    {
                        if (source == ProviderFamily.Codex) (reading, account) = ReadCodexQuota(Paths.Home, CodexHome);
                        else reading = ClientQuotaQuery.Read(source, Paths.Home);
                    }
                    catch { reading = new(ClientQuotaStatus.Unavailable); }
                    Post(() => FinishQuota(source, reading, account, authStamp));
                });
            }
            if (changed) PublishQuotas();
        }
        finally { ArmQuotaTimer(); }
    }

    private void ArmQuotaTimer()
    {
        _quotaTimer?.Dispose();
        _quotaTimer = null;
        if (_paused || !Online || QuotaInterval <= TimeSpan.Zero) return;
        var now = DateTimeOffset.UtcNow;
        var next = PolledFamilies.Where(f => f != ProviderFamily.Codex || Settings.CodexLiveQuery)
            .Select(f => _quotaPolls.TryGetValue(f, out var p) ? p.DueAt(QuotaInterval, _quotaRecoveredAt, now) : now)
            .Min();
        if (next is not { } due) return;
        _quotaTimer = new Timer(_ => Post(() => PollQuotas()), null, due > now ? due - now : TimeSpan.Zero, Timeout.InfiniteTimeSpan);
    }

    private static (ClientQuotaReading Reading, CodexAccount? Account) ReadCodexQuota(string home, string codexHome)
    {
        if (ProcessRunner.Locate("codex", home) is not { } exe) return (new(ClientQuotaStatus.ClientMissing), null);
        if (CodexAuthResolver.Resolve(CodexAuthInputs.Collect(codexHome)).Item1.Mode.IsApiMode())
            return (new(ClientQuotaStatus.ApiMode), null);
        var result = CodexAppServer.Query(exe, codexHome, true);
        return result is null ? (new(ClientQuotaStatus.Unavailable), null) : (result.QuotaReading, result.Account);
    }

    private void FinishQuota(ProviderFamily family, ClientQuotaReading reading, CodexAccount? account, DateTime? authStamp)
    {
        if (family == ProviderFamily.Codex)
        {
            ObserveCodexAuthFile();
            if (!Settings.CodexLiveQuery || _codexAuthStamp != authStamp || _codexPollRestartNeeded)
            {
                _quotaPolls[family].Finish(new(ClientQuotaStatus.Unavailable));
                _quotaPolls[family].ClearReading();
                _codexPollRestartNeeded = false;
                PublishQuotas();
                PollQuotas();
                ScheduleRecompute();
                return;
            }
            if (account is not null)
            {
                if (_codexAccount is { } previous && !previous.Matches(account))
                {
                    _quotaPolls[family].ClearReading();
                    _codexLogSince = DateTimeOffset.UtcNow;
                }
                _codexAccount = account;
            }
            else if (reading.Status != ClientQuotaStatus.Unavailable) _codexAccount = null;
        }
        _quotaPolls[family].Finish(reading);
        PublishQuotas();
        ArmQuotaTimer();
        ScheduleRecompute();
    }

    private void PublishQuotas() =>
        ClientQuotasChanged?.Invoke(_quotaPolls.Where(pair => pair.Value.Reading is not null)
            .ToDictionary(pair => pair.Key, pair => pair.Value.Reading!),
            _quotaPolls.Where(pair => pair.Value.IsRunning).Select(pair => pair.Key).ToHashSet());

    private void ObserveCodexAuthFile()
    {
        var path = Path.Combine(CodexHome, "auth.json");
        var stamp = File.Exists(path) ? File.GetLastWriteTimeUtc(path) : DateTime.MinValue;
        var previous = _codexAuthStamp;
        _codexAuthStamp = stamp;
        if (previous is null)
        {
            if (stamp != DateTime.MinValue) _codexLogSince = new DateTimeOffset(stamp);
            return;
        }
        if (previous == stamp) return;
        _codexAccount = null;
        _codexLogSince = stamp != DateTime.MinValue ? new DateTimeOffset(stamp) : DateTimeOffset.UtcNow;
        if (_quotaPolls.TryGetValue(ProviderFamily.Codex, out var poll))
        {
            _codexPollRestartNeeded = poll.IsRunning;
            poll.ClearReading();
        }
        PublishQuotas();
        PollQuotas();
    }

    public MonitorSnapshot Recompute()
    {
        ObserveCodexAuthFile();
        var now = DateTimeOffset.UtcNow;
        var sessions = StatusLineReader.Records(Paths.StatusLineDir, now);
        var desktop = ClaudeDesktopSnapshot.Read(Paths);
        var query = _store is null ? null : new UsageQuery(_store, _pricing);

        var claudeAuth = new List<AuthState>();
        var codeInputs = new List<(ClaudeAuthResult, List<StatusLineRecord>)>();
        foreach (var (r, dir) in _claude)
        {
            var res = r;
            var observed = sessions.Where(s => TokPulsePaths.PathEq(s.ConfigDir, dir) && now - s.CapturedAt < ClaudeAuthResolver.ActiveSessionWindow)
                                   .Select(s => s.ObservedMode).Where(m => m is not null).Select(m => m!.Value.Mode).Distinct().ToList();
            if (observed.Count == 1 && res.State.Mode is AuthMode.Unknown or AuthMode.LoggedOut)
                res = res with { State = res.State with { Mode = observed[0], Confidence = AuthConfidence.Observed } };
            claudeAuth.Add(res.State);
            codeInputs.Add((res, sessions));
        }
        if (desktop.AuthState is { } da) claudeAuth.Add(da);
        var claudeAccounts = QuotaAggregator.ClaudeAccounts(codeInputs, desktop, now);
        ApiModeInfo? claudeApi = null;
        if (_claude.FirstOrDefault().Result?.State is { } p && p.Mode.IsApiMode())
            claudeApi = new ApiModeInfo(ClientKind.ClaudeCode, p.Mode, p.Mode == AuthMode.CloudProvider ? p.CloudProvider ?? p.Mode.Label() : p.Mode.Label(), p.EndpointHost);
        var claudeNotes = new List<string>();
        if (_claudeExe is null) claudeNotes.Add("未找到 claude 命令，认证状态仅能部分确认");
        if (!_initialScanDone) claudeNotes.Add("正在建立本地用量索引…");
        var claude = new FamilySnapshot { Family = ProviderFamily.Claude, Auth = claudeAuth, Accounts = claudeAccounts, ApiMode = claudeApi,
                                          Usage = query?.Summary(ProviderFamily.Claude, now) ?? new UsageSummary { Family = ProviderFamily.Claude }, DataNotes = claudeNotes };

        var recent = CodexAuthResolver.RecentSessions(CodexHome);
        var codexQuota = _quotaPolls.GetValueOrDefault(ProviderFamily.Codex)?.Reading;
        var currentCodexAccount = _codexAccount ?? (codexQuota?.Status == ClientQuotaStatus.SignInRequired ? new("signedOut", null, null) : null);
        var (cState, cId) = CodexAuthResolver.Resolve(CodexAuthInputs.Collect(CodexHome, currentCodexAccount, recent.Providers) with { Now = now });
        var codexAuth = new List<AuthState> { cState };
        if (recent.DesktopSeen)
            codexAuth.Add(cState with { Client = ClientKind.CodexDesktop, Notes = cState.Notes.Append($"Codex Desktop 与 Codex CLI 共用 {CodexHome}，认证与额度相同").ToList() });
        var codexAccounts = new List<AccountQuota>();
        ApiModeInfo? codexApi = null;
        if (cState.Mode is AuthMode.OfficialSubscription or AuthMode.MixedMode)
        {
            var windows = codexQuota?.Windows.ToList() ?? [];
            if (_ingestor?.LatestCodexRateLimits is { } rl && rl.ObservedAt >= (_codexLogSince ?? DateTimeOffset.MinValue))
            {
                var matching = codexQuota?.Status != ClientQuotaStatus.Available ? rl.Windows :
                    rl.Windows.Where(log => windows.Any(window => window.Id == log.Id &&
                        (window.WindowMinutes is null || log.WindowMinutes is null || log.WindowMinutes == window.WindowMinutes)));
                windows = QuotaAggregator.MergeWindows(windows, matching);
                if (cId?.PlanLabel is null && Redact.PlanLabel(codexQuota?.Plan ?? rl.PlanType) is { } pl)
                    cId = (cId ?? new AccountIdentity()) with { PlanLabel = pl };
            }
            var notes = windows.Count == 0 ? new List<string> { "暂未获取到 Codex 额度数据" } : new List<string>();
            if (codexQuota is { Status: ClientQuotaStatus.Available, OrdinaryUsageAllowed: false } &&
                windows.Any(w => !w.IsStale(now) && !w.IsAwaitingUpdate(now)))
                notes.Add("Codex 当前通报套餐内请求暂不可用。");
            codexAccounts.Add(new AccountQuota
            {
                Id = $"codex:{Redact.Hash(CodexHome)}", Family = ProviderFamily.Codex, Identity = cId ?? new AccountIdentity(),
                Clients = recent.DesktopSeen ? new() { ClientKind.CodexCLI, ClientKind.CodexDesktop } : new() { ClientKind.CodexCLI },
                Windows = windows, UpdatedAt = windows.Count > 0 ? windows.Max(w => w.ObservedAt) : null,
                Notes = notes,
            });
        }
        else if (cState.Mode.IsApiMode()) codexApi = new ApiModeInfo(ClientKind.CodexCLI, cState.Mode, cState.Mode.Label(), cState.EndpointHost);
        var codex = new FamilySnapshot { Family = ProviderFamily.Codex, Auth = codexAuth, Accounts = codexAccounts, ApiMode = codexApi,
                                         Usage = query?.Summary(ProviderFamily.Codex, now) ?? new UsageSummary { Family = ProviderFamily.Codex },
                                         DataNotes = codexQuota?.Status == ClientQuotaStatus.ClientMissing ? new() { "未找到 codex 命令" } : new() };

        // History + forecasts; Claude Desktop's own local samples seed the history once per new sample.
        var seed = new List<UsageStore.QuotaSample>();
        if (desktop.AccountId is { } desktopId && desktop.LatestSample?.At is { } newest && newest != _lastDesktopSeeded)
        {
            seed = desktop.HistorySamples(desktopId).Where(s => _lastDesktopSeeded is null || s.At > _lastDesktopSeeded).ToList();
            _lastDesktopSeeded = newest;
        }
        claudeAccounts = QuotaForecaster.Enrich(claudeAccounts, _store, seed, now);
        codexAccounts = QuotaForecaster.Enrich(codexAccounts, _store, null, now);
        claude = claude with { Accounts = claudeAccounts };
        codex = codex with { Accounts = codexAccounts };
        var reliableCodex = codexQuota?.Status == ClientQuotaStatus.Available ? codexAccounts
            : codexAccounts.Select(a => a with { Windows = a.Windows.Where(w => w.Source != QuotaDataSource.CodexAppServer).ToList() });
        var observedClients = PolledFamilies.Where(f => f != ProviderFamily.Codex).Select(f =>
            _quotaPolls.GetValueOrDefault(f)?.Reading?.HealthAccount(f, now)).OfType<AccountQuota>();
        var monitoredAccounts = claudeAccounts.Concat(reliableCodex).Concat(observedClients).ToList();
        if (Settings.LowQuotaNotifications)
        {
            var stateFile = Path.Combine(Paths.AppData, "alert-state.json");
            _alertState ??= File.Exists(stateFile) ? JsonSerializer.Deserialize<Dictionary<string, string>>(File.ReadAllText(stateFile)) ?? new() : new();
            var plan = QuotaAlertPlanner.Plan(monitoredAccounts, _alertState, now, Settings.WarningBelowPercent, Settings.CriticalBelowPercent);
            if (plan.State.Count != _alertState.Count || plan.State.Any(kv => !_alertState.TryGetValue(kv.Key, out var v) || v != kv.Value))
            {
                _alertState = plan.State;
                try { Json.WriteAtomically(stateFile, JsonSerializer.Serialize(_alertState)); } catch { }
            }
            if (plan.Alerts.Count > 0) Alerts?.Invoke(plan.Alerts);
        }

        var (level, reason) = QuotaAggregator.Health(monitoredAccounts, now, Settings.HealthUsesTightestWindow,
                                                     Settings.WarningBelowPercent, Settings.CriticalBelowPercent);
        var installed = new List<string>();
        if (HelperPath is not null)
        {
            var inst = new StatusLineInstaller(Paths, HelperPath);
            installed = Dirs().Where(d => inst.GetState(d) is StatusLineInstaller.State.Installed or StatusLineInstaller.State.InstalledChained).ToList();
        }
        var snap = new MonitorSnapshot
        {
            GeneratedAt = now, Claude = claude, Codex = codex, Health = level, HealthReason = reason,
            StatusLine = new StatusLineSummary(installed, sessions.FirstOrDefault()?.CapturedAt, HelperPath is not null),
            TodayTokens = query?.TodayTokens(now),
            IndexingUsageSources = _clientScanRunning && !_clientScanFinished,
            CodexQuotaStatus = Settings.CodexLiveQuery ? codexQuota?.Status : ClientQuotaStatus.Disabled,
        };
        try { Json.WriteAtomically(Paths.QuotaCacheFile, SnapshotJson.Serialize(snap)); } catch { }
        Last = snap;
        SnapshotChanged?.Invoke(snap);
        return snap;
    }

    public static MonitorSnapshot? LoadCached(TokPulsePaths paths)
    {
        try { return File.Exists(paths.QuotaCacheFile) ? SnapshotJson.Deserialize(File.ReadAllText(paths.QuotaCacheFile)) : null; } catch { return null; }
    }

    public void Dispose()
    {
        _clientScanStop.Cancel();
        foreach (var w in _watchers) w.Dispose();
        _heartbeat?.Dispose();
        _quotaTimer?.Dispose();
        try { _clientScan?.GetAwaiter().GetResult(); } catch { }
        _queue.CompleteAdding();
        _store?.Dispose();
        _clientScanStop.Dispose();
    }
}
