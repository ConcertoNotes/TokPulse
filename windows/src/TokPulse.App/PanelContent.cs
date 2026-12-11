using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using TokPulse.Core;
using Windows.UI;

namespace TokPulse.App;

/// Code-built panel (no WebView, no third-party UI kit). Mirrors the macOS panel: header / capsule switch /
/// pills, a scrolling middle section (max panel height 620 DIP) and a fixed footer.
public sealed partial class PanelContent
{
    public const double MaxHeightDip = 620;
    private readonly HealthPanelWindow _owner;
    private readonly StackPanel _top = new() { Spacing = 9 };
    private readonly StackPanel _body = new() { Spacing = 9 };
    private readonly ScrollViewer _scroll = new() { VerticalScrollBarVisibility = ScrollBarVisibility.Hidden, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled };
    private readonly Grid _footer = new() { ColumnSpacing = 6 };
    private bool _billing;
    private bool _allUsageSources;
    private bool _detached;
    private Button? _refresh;
    private DispatcherTimer? _countdown;
    public Grid Root { get; } = new() { Padding = new Thickness(12), RowSpacing = 9 };

    public PanelContent(HealthPanelWindow owner)
    {
        _owner = owner;
        Root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        Root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        Root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        // Apple-style sheen on top of the acrylic backdrop.
        var sheen = new Rectangle { Height = 110, VerticalAlignment = VerticalAlignment.Top, IsHitTestVisible = false, Margin = new Thickness(-12, -12, -12, 0),
                                    Fill = Ui.Gradient(Color.FromArgb(46, 255, 255, 255), Color.FromArgb(0, 255, 255, 255), vertical: true) };
        Grid.SetRowSpan(sheen, 3); Root.Children.Add(sheen);
        _scroll.Content = _body;
        Root.Children.Add(_top);
        Grid.SetRow(_scroll, 1); Root.Children.Add(_scroll);
        Grid.SetRow(_footer, 2); Root.Children.Add(_footer);
        App.Current.SnapshotChanged += OnSnapshot;
        App.Current.RefreshStateChanged += OnRefreshState;
        App.Current.ClientQuotaChanged += OnClientQuotaChanged;
        // Countdowns are recomputed locally every 30 s while visible — no server requests.
        _countdown = new DispatcherTimer { Interval = TimeSpan.FromSeconds(30) };
        _countdown.Tick += (_, _) =>
        {
            if (!_billing || _activityRequest?.Today != DateTime.Today) Rebuild();
        };
        _countdown.Start();
        Rebuild();
    }

    public void Detach()
    {
        _detached = true;
        App.Current.SnapshotChanged -= OnSnapshot;
        App.Current.RefreshStateChanged -= OnRefreshState;
        App.Current.ClientQuotaChanged -= OnClientQuotaChanged;
        _countdown?.Stop(); _countdown = null;
    }

    public void FocusFirst() => _refresh?.Focus(FocusState.Programmatic);
    private void OnSnapshot(MonitorSnapshot _) => Rebuild();
    private void OnRefreshState() => Rebuild();
    private void OnClientQuotaChanged(ProviderFamily family)
    {
        if (!_billing && Family == family) Rebuild();
    }
    private ProviderFamily Family => App.Current.Settings.SelectedFamily;
    private bool MainQuotaFamily => Family is ProviderFamily.Claude or ProviderFamily.Codex;
    private bool LookingAtLiveQuota => !_billing && (ClientQuotaQuery.IsSupported(Family) ||
        Family == ProviderFamily.Codex && App.Current.Settings.CodexLiveQuery);
    private ProviderFamily? Source => _billing && _allUsageSources ? null : Family;

    /// Natural height, capped so the middle section scrolls instead of the panel covering the screen.
    public double DesiredHeight(double width, double maxHeight)
    {
        var inf = new Windows.Foundation.Size(width - 24, double.PositiveInfinity);
        _top.Measure(inf); _body.Measure(inf); _footer.Measure(inf);
        double chrome = 24 + 18 + _top.DesiredSize.Height + _footer.DesiredSize.Height;
        return chrome + Math.Min(_body.DesiredSize.Height, Math.Max(80, maxHeight - chrome));
    }

    private void Rebuild()
    {
        var snap = App.Current.Snapshot;
        _top.Children.Clear(); _body.Children.Clear(); _footer.Children.Clear();
        _top.Children.Add(Header());
        _top.Children.Add(SourcePicker());
        _top.Children.Add(TabRow(snap));
        _top.Children.Add(Ui.CardDivider());
        if (!_billing && !MainQuotaFamily) _body.Children.Add(ClientQuotaCard(Family));
        else if (snap is null) _body.Children.Add(Ui.Card(Ui.Text("正在读取本地数据…", 12, secondary: true)));
        else if (_billing) BillingSection(snap.GeneratedAt);
        else Overview(snap.For(Family));
        BuildFooter(snap);
        _owner.Relayout();
    }

    // ── header / switchers / footer ────────────────────────────────────────

    private UIElement Header()
    {
        var (title, subtitle) = Ui.Greeting();
        var g = new Grid { ColumnSpacing = 10 };
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        g.ColumnDefinitions.Add(new ColumnDefinition());
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        g.Children.Add(Ui.LogoTile(34));
        var t = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        t.Children.Add(Ui.Text(title, 14, FontWeights.SemiBold));
        t.Children.Add(Ui.Text(subtitle, 10.5, secondary: true));
        Grid.SetColumn(t, 1); g.Children.Add(t);
        var refreshing = App.Current.IsRefreshing || LookingAtLiveQuota && App.Current.IsCheckingClientQuota(Family);
        _refresh = Ui.IconButton(refreshing ? "" : "", "刷新当前页面（30 秒内重复点击使用缓存）", () =>
        {
            if (LookingAtLiveQuota) App.Current.Engine.RefreshClientQuota(Family);
            else App.Current.ManualRefresh();
        });
        _refresh.Background = new SolidColorBrush(Colors.Transparent);
        Grid.SetColumn(_refresh, 2); g.Children.Add(_refresh);
        return g;
    }

    private UIElement TabRow(MonitorSnapshot? snap)
    {
        var g = new Grid();
        g.ColumnDefinitions.Add(new ColumnDefinition()); g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var p = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        foreach (var (label, billing) in new[] { ("额度", false), ("用量", true) })
        {
            var on = billing == _billing;
            var pill = new Border { CornerRadius = new CornerRadius(10), Padding = new Thickness(10, 3, 10, 3),
                                    Background = on ? Ui.CoralBrush() : new SolidColorBrush(Colors.Transparent),
                                    Child = Ui.Text(label, 11.5, on ? FontWeights.SemiBold : FontWeights.Normal, secondary: !on, color: on ? Colors.White : null) };
            p.Children.Add(Ui.Plain(pill, () =>
            {
                if (_billing == billing) return;
                _billing = billing;
                _expanded = _modelsExpanded = false;
                Rebuild();
                _scroll.ChangeView(null, 0, null, true);
            }));
        }
        g.Children.Add(p);
        var right = Ui.Text(RightLabel(snap), 11, secondary: true, trim: true);
        right.MaxWidth = 175;
        Grid.SetColumn(right, 1); g.Children.Add(right);
        return g;
    }

    private string RightLabel(MonitorSnapshot? snap)
    {
        if (_billing) return Ui.Today();
        if (!MainQuotaFamily) return App.Current.ClientQuota(Family)?.Plan ?? "";
        if (snap is null) return "";
        var f = snap.For(Family);
        if (f.Auth.Any(a => a.Mode == AuthMode.MixedMode)) return "混合模式";
        if (f.ApiMode is not null && f.Accounts.Count == 0) return "API 模式";
        if (f.ApiMode is not null) return "订阅 + API";
        if (f.Accounts.Count > 0 || f.Auth.Any(a => a.Mode == AuthMode.Expired)) return "订阅模式";
        return "未连接";
    }

    private void BuildFooter(MonitorSnapshot? s)
    {
        _footer.ColumnDefinitions.Clear();
        _footer.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        _footer.ColumnDefinitions.Add(new ColumnDefinition());
        _footer.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        HealthLevel level; string text;
        if (!_billing && !MainQuotaFamily) (level, text) = ClientQuotaFooter(Family);
        else if (s is null) (level, text) = (HealthLevel.Unknown, "等待数据");
        else if (s.Claude.DataNotes.Concat(s.Codex.DataNotes).Any(n => n.Contains("索引"))) (level, text) = (HealthLevel.Warning, "正在建立本地索引");
        else if (_billing) (level, text) = s.IndexingUsageSources == true
            ? (HealthLevel.Warning, "正在建立本地用量索引") : (HealthLevel.Ok, "用量 · 来自本地记录");
        else (level, text) = PrimaryQuotaFooter(s);
        _footer.Children.Add(Ui.Dot(Ui.Health(level), 6));
        var t = Ui.Text(text, 10.5, secondary: true); Grid.SetColumn(t, 1); _footer.Children.Add(t);
        var gear = Ui.IconButton("", "设置", () => App.Current.OpenSettings());
        gear.Background = new SolidColorBrush(Colors.Transparent);
        Grid.SetColumn(gear, 2); _footer.Children.Add(gear);
    }

    private (HealthLevel Level, string Text) PrimaryQuotaFooter(MonitorSnapshot snapshot)
    {
        var family = snapshot.For(Family);
        var account = family.Accounts.FirstOrDefault(a => a.Id == App.Current.Settings.SelectedClaudeAccountId) ?? family.Accounts.FirstOrDefault();
        var now = DateTimeOffset.UtcNow;
        if (Family == ProviderFamily.Codex && App.Current.Settings.CodexLiveQuery)
        {
            if (App.Current.IsCheckingClientQuota(Family)) return (HealthLevel.Unknown, "正在读取 Codex 额度");
            if (!App.Current.Engine.Online) return (HealthLevel.Warning, "离线 · 暂停额度查询");
            if (snapshot.CodexQuotaStatus == ClientQuotaStatus.Unavailable)
                return (HealthLevel.Warning, account?.UpdatedAt is { } at ? $"Codex · {Ui.Relative(at)}读数 · 在线同步失败" : "Codex · 在线同步失败");
        }
        if (account is null) return (HealthLevel.Unknown, "本机用量 · 随日志更新");
        if (family.Auth.Any(a => a.Mode == AuthMode.Expired && account.Clients.Contains(a.Client)))
            return (HealthLevel.Warning, "登录已过期 · 额度待更新");
        if (account.Windows.Count == 0 || account.Windows.Any(w => w.IsAwaitingUpdate(now)))
            return (HealthLevel.Warning, "额度待更新");
        var oldest = account.Windows.Min(w => w.ObservedAt);
        return account.Windows.Any(w => w.IsStale(now))
            ? (HealthLevel.Warning, $"额度 · {Ui.Relative(oldest)}读数")
            : (HealthLevel.Ok, $"额度 · {Ui.Relative(oldest)}更新");
    }

    // ── overview ───────────────────────────────────────────────────────────

    private void Overview(FamilySnapshot f)
    {
        if (f.Auth.FirstOrDefault(a => a.Mode == AuthMode.Expired) is { } exp)
            _body.Children.Add(Banner(HealthLevel.Warning, "", "官方账号登录已过期",
                $"上次额度快照已失效，请在 {exp.Client.DisplayName()} 官方客户端重新登录。本地用量统计不受影响。"));
        if (f.ShowQuotaSection) QuotaSection(f);          // API mode: no quota area at all
        if (f.ApiMode is { } api) _body.Children.Add(ApiCard(api));
        foreach (var n in f.Auth.Where(a => a.Mode == AuthMode.MixedMode).SelectMany(a => a.Notes))
            _body.Children.Add(Banner(HealthLevel.Warning, "", "混合认证", n));
        _body.Children.Add(UsageCard(f.Usage));
        if (f.Accounts.Count == 0 && f.ApiMode is null && f.Auth.All(a => a.Mode is AuthMode.LoggedOut or AuthMode.Unknown))
            _body.Children.Add(Banner(HealthLevel.Unknown, "", f.Family == ProviderFamily.Claude ? "未连接 Claude 官方账号" : "未连接 Codex 官方账号",
                                      "TOKPULSE 不负责登录。请在官方客户端中登录，或直接查看官方用量页面。", f.Family));
    }

    private static UIElement Banner(HealthLevel level, string glyph, string title, string text, ProviderFamily? link = null)
    {
        var p = new StackPanel { Spacing = 5 };
        var head = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        var c = level == HealthLevel.Unknown ? (Color?)null : Ui.HealthText(level);
        head.Children.Add(new FontIcon { Glyph = glyph, FontSize = 12, Foreground = c is { } cc ? Ui.Brush(cc) : null });
        head.Children.Add(Ui.Text(title, 12.5, FontWeights.SemiBold, color: c));
        p.Children.Add(head);
        p.Children.Add(Ui.CardDivider());
        p.Children.Add(Ui.Text(text, 10.5, secondary: true, wrap: true));
        if (link is { } l) p.Children.Add(Ui.UsageLink(l));
        return Ui.Card(p, 11, level == HealthLevel.Unknown ? null : Ui.Health(level));
    }

    private void QuotaSection(FamilySnapshot f)
    {
        var selId = App.Current.Settings.SelectedClaudeAccountId;
        var acc = f.Accounts.FirstOrDefault(a => a.Id == selId) ?? f.Accounts[0];
        if (f.Accounts.Count > 1)
        {
            var chips = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            foreach (var a in f.Accounts)
            {
                var on = a.Id == acc.Id; var id = a.Id;
                var chip = new Border { CornerRadius = new CornerRadius(10), Padding = new Thickness(10, 3, 10, 3),
                                        Background = Ui.Brush(on ? Color.FromArgb(46, 222, 118, 88) : Ui.Fill(0.05)),
                                        Child = Ui.Text(string.Join(" + ", a.Clients.Select(c => c.ShortName())), 11, FontWeights.SemiBold, secondary: !on, color: on ? Ui.CoralDeep : null) };
                chips.Children.Add(Ui.Plain(chip, () => { App.Current.Settings.SelectedClaudeAccountId = id; App.Current.Settings.Save(App.Current.Paths.SettingsFile); Rebuild(); }));
            }
            _body.Children.Add(chips);
        }
        var p = new StackPanel { Spacing = 9 };
        var head = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        head.Children.Add(ToolIcons.Icon(acc.Family, 26));
        var names = new StackPanel { Spacing = 1 };
        var line = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        line.Children.Add(Ui.Text(acc.DisplayTitle, 12.5, FontWeights.SemiBold));
        if (acc.Identity.PlanLabel is { } plan)
            line.Children.Add(new Border { CornerRadius = new CornerRadius(7), Padding = new Thickness(6, 1, 6, 1), Background = Ui.CoralBrush(),
                                           Child = Ui.Text(plan, 9.5, FontWeights.Bold, color: Colors.White) });
        names.Children.Add(line);
        names.Children.Add(Ui.Text("官方订阅 · " + string.Join(" / ", acc.Clients.Select(c => c.DisplayName())), 10, secondary: true));
        head.Children.Add(names);
        p.Children.Add(head);
        var now = DateTimeOffset.UtcNow;
        if (acc.Windows.Count == 0)
        {
            foreach (var n in acc.Notes) p.Children.Add(Ui.Note("", n));
            p.Children.Add(Ui.UsageLink(acc.Family));
        }
        else
        {
            for (int i = 0; i < acc.Windows.Count; i++)
            {
                if (i > 0) p.Children.Add(Ui.CardDivider());
                var window = acc.Windows[i];
                bool cached = acc.Family == ProviderFamily.Codex && window.Source == QuotaDataSource.CodexAppServer &&
                              App.Current.Snapshot?.CodexQuotaStatus == ClientQuotaStatus.Unavailable;
                p.Children.Add(QuotaBar(window, now, cached));
            }
            p.Children.Add(Ui.CardDivider());
            var anyStale = acc.Windows.Any(w => w.IsStale(now));
            var src = string.Join(" + ", acc.Windows.Select(w => w.Source.Label()).Distinct());
            var foot = new Grid();
            foot.ColumnDefinitions.Add(new ColumnDefinition()); foot.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            foot.Children.Add(Ui.Text($"{src} · 更新于 {Ui.Relative(acc.UpdatedAt)}", 9.5, color: anyStale ? Ui.Health(HealthLevel.Warning) : null, secondary: !anyStale, trim: true));
            var link = Ui.UsageLink(acc.Family, compact: true); Grid.SetColumn(link, 1); foot.Children.Add(link);
            p.Children.Add(foot);
            foreach (var n in acc.Notes) p.Children.Add(Ui.Note("", n));
        }
        _body.Children.Add(Ui.Card(p, 11));
    }

    private static UIElement QuotaBar(QuotaWindow w, DateTimeOffset now, bool cached = false)
    {
        var awaiting = w.IsAwaitingUpdate(now);
        var stale = cached || w.IsStale(now);
        var level = awaiting || stale ? HealthLevel.Unknown : EnumText.ForRemaining(w.RemainingPercent);
        var c = Ui.Health(level);
        var p = new StackPanel { Spacing = 4 };
        var top = new Grid();
        top.ColumnDefinitions.Add(new ColumnDefinition()); top.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        top.Children.Add(Ui.Text(w.Label, 11.5, FontWeights.Medium, trim: true));
        var right = awaiting ? Ui.Text("等待更新", 11, FontWeights.Medium, secondary: true)
                  : Ui.Text($"剩余 {Ui.QuotaPercent(w.RemainingPercent)}", 12.5, FontWeights.Bold, color: stale ? null : c, secondary: stale);
        Grid.SetColumn(right, 1); top.Children.Add(right);
        p.Children.Add(top);
        p.Children.Add(Ui.Bar(awaiting ? 0 : w.RemainingPercent / 100, c, 6));
        var bottom = new Grid();
        bottom.ColumnDefinitions.Add(new ColumnDefinition()); bottom.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        bottom.Children.Add(Ui.Text(w.ResetsAt is { } r
            ? (awaiting ? $"已于 {Ui.Clock(r)} 重置，等待新数据" : $"{Ui.Countdown(r, now)} · {Ui.Clock(r)}")
            : (w.Source == QuotaDataSource.ClaudeDesktopLocalHistory ? "Desktop 不记录重置时间" : "重置时间未知"), 9.5, secondary: true));
        if (!awaiting)
        {
            var used = Ui.Text($"已用 {Ui.QuotaPercent(w.UsedPercent)}", 9.5, secondary: true);
            Grid.SetColumn(used, 1); bottom.Children.Add(used);
        }
        p.Children.Add(bottom);
        if (Trend(w, now) is { } trend) p.Children.Add(trend);
        return p;
    }

    /// Sparkline of recent observations + "at the current pace…" text (real observations only).
    private static UIElement? Trend(QuotaWindow w, DateTimeOffset now)
    {
        var pts = w.History ?? new();
        var (text, level) = ForecastText(w, now);
        if (pts.Count < 2 && text is null) return null;
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        if (pts.Count >= 2)
        {
            const double W = 70, H = 20;
            var t0 = pts[0].At; var span = Math.Max(1, (pts[^1].At - t0).TotalSeconds);
            var line = new PointCollection();
            foreach (var p in pts) line.Add(new Windows.Foundation.Point((p.At - t0).TotalSeconds / span * W, H - p.Used / 100 * H));
            var c = new Canvas { Width = W, Height = H };
            c.Children.Add(new Polyline { Points = line, Stroke = Ui.Brush(Color.FromArgb(220, 222, 118, 88)), StrokeThickness = 1.4,
                                          StrokeLineJoin = PenLineJoin.Round });
            ToolTipService.SetToolTip(c, $"已用比例变化（{pts.Count} 个观测点）");
            row.Children.Add(c);
        }
        if (text is not null)
            row.Children.Add(Ui.Text(text, 9.5, level == HealthLevel.Unknown ? FontWeights.Normal : FontWeights.Medium,
                                     color: level == HealthLevel.Unknown ? null : Ui.HealthText(level), secondary: level == HealthLevel.Unknown, wrap: true));
        return row;
    }

    private static (string? Text, HealthLevel Level) ForecastText(QuotaWindow w, DateTimeOffset now)
    {
        if (w.Forecast is not { } f) return (null, HealthLevel.Unknown);
        var rate = f.RatePerHour is { } r ? $" · 约 {r:0.0}%/小时" : "";
        string Dur(TimeSpan s) { var t = s < TimeSpan.FromMinutes(1) ? TimeSpan.FromMinutes(1) : s;
            return t.TotalDays >= 1 ? $"{(int)t.TotalDays} 天 {t.Hours} 小时" : t.TotalHours >= 1 ? $"{(int)t.TotalHours} 小时 {t.Minutes} 分" : $"{t.Minutes} 分钟"; }
        return f.Kind switch
        {
            ForecastKind.Exhausted => ("已用完", HealthLevel.Critical),
            ForecastKind.ExhaustsBeforeReset when f.ExhaustAt is { } e =>
                ($"按当前速度约 {Dur(e - now)} 后用完，早于重置{rate}", e - now < TimeSpan.FromHours(1) ? HealthLevel.Critical : HealthLevel.Warning),
            ForecastKind.SafeUntilReset => ($"按当前速度，重置前不会用完{rate}", HealthLevel.Unknown),
            ForecastKind.ExhaustsAt when f.ExhaustAt is { } e => ($"按当前速度约 {Dur(e - now)} 后用完{rate}", HealthLevel.Unknown),
            ForecastKind.Idle => ("近期用量平稳", HealthLevel.Unknown),
            ForecastKind.StaleData when (w.History?.Count ?? 0) >= 2 => ("数据较旧，暂不预测", HealthLevel.Unknown),
            _ => (null, HealthLevel.Unknown),
        };
    }

    private static UIElement ApiCard(ApiModeInfo api)
    {
        var p = new StackPanel { Spacing = 3 };
        var g = new Grid { ColumnSpacing = 7 };
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); g.ColumnDefinitions.Add(new ColumnDefinition()); g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        g.Children.Add(ToolIcons.Icon(ToolIcons.FamilyOf(api.Client), 22));
        var title = Ui.Text(api.Mode == AuthMode.CloudProvider ? api.Label : api.Mode.Label(), 12.5, FontWeights.SemiBold);
        Grid.SetColumn(title, 1); g.Children.Add(title);
        var dot = Ui.Dot(Ui.Health(HealthLevel.Ok), 7); Grid.SetColumn(dot, 2); g.Children.Add(dot);
        p.Children.Add(g);
        var sub = api.Mode switch
        {
            AuthMode.ThirdPartyApi => $"{api.EndpointHost ?? "自定义地址"} · 自定义渠道",
            AuthMode.OfficialApiKey => $"{api.EndpointHost ?? "api.anthropic.com"} · 按量计费",
            _ => $"{api.Client.DisplayName()} · 云服务商计费",
        };
        p.Children.Add(Ui.Text(sub, 11, secondary: true, trim: true));
        return Ui.Card(p, 11);
    }

    private static UIElement UsageCard(UsageSummary u)
    {
        var p = new StackPanel { Spacing = 7 };
        p.Children.Add(Ui.Text("今日本机 Token 消耗", 11, secondary: true));
        p.Children.Add(Ui.Text(Ui.Tokens(u.Today.Total), 24, FontWeights.SemiBold, color: Ui.Coral));
        var two = new Grid { ColumnSpacing = 6 };
        two.ColumnDefinitions.Add(new ColumnDefinition()); two.ColumnDefinitions.Add(new ColumnDefinition());
        two.Children.Add(Ui.StatTile("API 等值费用", Ui.Usd(u.TodayCostUSD), 16));
        var cache = Ui.StatTile("输入缓存命中率", u.Today.CacheHitRate is { } hr ? $"{hr * 100:0.0}%" : "—", 16);
        Grid.SetColumn(cache, 1); two.Children.Add(cache);
        p.Children.Add(two);
        p.Children.Add(Ui.CardDivider());
        foreach (var (k, v) in new[] { ("输入 Tokens", u.Today.Input), ("缓存读取", u.Today.CacheRead), ("缓存写入", u.Today.CacheWrite), ("输出 Tokens", u.Today.Output) })
            p.Children.Add(KV(k, Ui.TokensPrecise(v)));
        if (u.TodayByModel.Count > 0)
        {
            p.Children.Add(Ui.CardDivider());
            p.Children.Add(Ui.Text("模型分布", 10.5, secondary: true));
            foreach (var m in u.TodayByModel.Take(2))
            {
                var row = new Grid { ColumnSpacing = 8 };
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(96) });
                row.ColumnDefinitions.Add(new ColumnDefinition());
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(58) });
                row.Children.Add(Ui.Text(m.Model, 10.5, trim: true));
                var bar = Ui.Bar(u.Today.Total > 0 ? (double)m.Tokens.Total / u.Today.Total : 0, Ui.Coral, 5);
                bar.VerticalAlignment = VerticalAlignment.Center;
                Grid.SetColumn(bar, 1); row.Children.Add(bar);
                var cost = Ui.Text(Ui.Usd(m.CostUSD), 10.5, secondary: true, right: true); Grid.SetColumn(cost, 2); row.Children.Add(cost);
                p.Children.Add(row);
            }
        }
        if (u.UnpricedModels.Count > 0) p.Children.Add(Ui.Text("未知价格模型未计入费用: " + string.Join(", ", u.UnpricedModels), 9.5, secondary: true, wrap: true));
        return Ui.Card(p, 12);
    }

    private static UIElement KV(string k, string v)
    {
        var g = new Grid();
        g.ColumnDefinitions.Add(new ColumnDefinition()); g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        g.Children.Add(Ui.Text(k, 11.5, secondary: true));
        var t = Ui.Text(v, 11.5, FontWeights.Medium); Grid.SetColumn(t, 1); g.Children.Add(t);
        return g;
    }
}
