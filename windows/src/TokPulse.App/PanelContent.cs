using System.Globalization;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using TokPulse.Core;
using Windows.UI;

namespace TokPulse.App;

/// Code-built panel (no WebView, no third-party UI kit). Mirrors the macOS panel: header / capsule switch /
/// pills, a scrolling middle section (max panel height 620 DIP) and a fixed footer.
public sealed class PanelContent
{
    public const double MaxHeightDip = 620;
    private readonly HealthPanelWindow _owner;
    private readonly StackPanel _top = new() { Spacing = 9 };
    private readonly StackPanel _body = new() { Spacing = 9 };
    private readonly ScrollViewer _scroll = new() { VerticalScrollBarVisibility = ScrollBarVisibility.Hidden, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled };
    private readonly Grid _footer = new() { ColumnSpacing = 6 };
    private bool _billing;
    private bool _expanded;
    private string _month = DateTime.Now.ToString("yyyy-MM", CultureInfo.InvariantCulture);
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
        // Countdowns are recomputed locally every 30 s while visible — no server requests.
        _countdown = new DispatcherTimer { Interval = TimeSpan.FromSeconds(30) };
        _countdown.Tick += (_, _) => Rebuild();
        _countdown.Start();
        Rebuild();
    }

    public void Detach()
    {
        App.Current.SnapshotChanged -= OnSnapshot;
        App.Current.RefreshStateChanged -= OnRefreshState;
        _countdown?.Stop(); _countdown = null;
    }

    public void FocusFirst() => _refresh?.Focus(FocusState.Programmatic);
    private void OnSnapshot(MonitorSnapshot _) => Rebuild();
    private void OnRefreshState() => Rebuild();
    private ProviderFamily Family => App.Current.Settings.SelectedFamily;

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
        _top.Children.Add(FamilySwitcher());
        _top.Children.Add(TabRow(snap));
        if (snap is null) _body.Children.Add(Ui.Card(Ui.Text("正在读取本地数据…", 12, secondary: true)));
        else if (_billing) BillingSection();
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
        _refresh = Ui.IconButton(App.Current.IsRefreshing ? "" : "", "刷新（30 秒内重复点击只重新读取缓存）", () => App.Current.ManualRefresh());
        _refresh.Background = new SolidColorBrush(Colors.Transparent);
        Grid.SetColumn(_refresh, 2); g.Children.Add(_refresh);
        return g;
    }

    private UIElement FamilySwitcher()
    {
        var g = new Grid { Padding = new Thickness(3), CornerRadius = new CornerRadius(17),
                           Background = Ui.Brush(Ui.Dark ? Color.FromArgb(20, 255, 255, 255) : Color.FromArgb(140, 255, 255, 255)) };
        g.ColumnDefinitions.Add(new ColumnDefinition()); g.ColumnDefinitions.Add(new ColumnDefinition());
        int i = 0;
        foreach (var f in new[] { ProviderFamily.Claude, ProviderFamily.Codex })
        {
            var on = f == Family;
            var label = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5, HorizontalAlignment = HorizontalAlignment.Center };
            label.Children.Add(ToolIcons.Icon(f, 15));
            label.Children.Add(Ui.Text(f == ProviderFamily.Claude ? "Claude" : "Codex", 12.5, FontWeights.SemiBold, secondary: !on, color: on ? Colors.White : null));
            var b = new Button
            {
                Content = label,
                HorizontalAlignment = HorizontalAlignment.Stretch, CornerRadius = new CornerRadius(14), Padding = new Thickness(0, 5, 0, 5),
                Background = on ? Ui.BrandBrush() : new SolidColorBrush(Colors.Transparent), BorderThickness = new Thickness(0),
            };
            var target = f;
            b.Click += (_, _) => { App.Current.Settings.SelectedFamily = target; App.Current.Settings.Save(App.Current.Paths.SettingsFile); Rebuild(); };
            Grid.SetColumn(b, i++); g.Children.Add(b);
        }
        return g;
    }

    private UIElement TabRow(MonitorSnapshot? snap)
    {
        var g = new Grid();
        g.ColumnDefinitions.Add(new ColumnDefinition()); g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var p = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        foreach (var (label, billing) in new[] { ("概览", false), ("账单 $", true) })
        {
            var on = billing == _billing;
            var pill = new Border { CornerRadius = new CornerRadius(10), Padding = new Thickness(10, 3, 10, 3),
                                    Background = on ? Ui.CoralBrush() : new SolidColorBrush(Colors.Transparent),
                                    Child = Ui.Text(label, 11.5, on ? FontWeights.SemiBold : FontWeights.Normal, secondary: !on, color: on ? Colors.White : null) };
            p.Children.Add(Ui.Plain(pill, () => { _billing = billing; _expanded = false; Rebuild(); }));
        }
        g.Children.Add(p);
        var right = Ui.Text(RightLabel(snap), 11, secondary: true);
        Grid.SetColumn(right, 1); g.Children.Add(right);
        return g;
    }

    /// Overview: which mode this family is in. Billing: today's date.
    private string RightLabel(MonitorSnapshot? snap)
    {
        if (_billing || snap is null) return Ui.Today();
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
        if (s is null) (level, text) = (HealthLevel.Unknown, "等待数据");
        else if (s.Claude.DataNotes.Concat(s.Codex.DataNotes).Any(n => n.Contains("索引"))) (level, text) = (HealthLevel.Warning, "正在建立本地索引");
        else if (s.Claude.Auth.Concat(s.Codex.Auth).Any(a => a.Mode == AuthMode.Expired) ||
                 (s.Claude.Accounts.Count + s.Codex.Accounts.Count > 0 && s.Health == HealthLevel.Unknown)) (level, text) = (HealthLevel.Warning, "额度数据待更新");
        else if (DateTimeOffset.UtcNow - s.GeneratedAt > TimeSpan.FromMinutes(15)) (level, text) = (HealthLevel.Warning, $"数据可能已过期 · {Ui.Relative(s.GeneratedAt)}更新");
        // TOKPULSE itself is current, but a quota source may lag (e.g. Claude Desktop's local record).
        else if (s.Claude.Accounts.Concat(s.Codex.Accounts).SelectMany(a => a.Windows).Where(w => w.IsStale(DateTimeOffset.UtcNow))
                  .Select(w => (DateTimeOffset?)w.ObservedAt).Min() is { } oldest)
            (level, text) = (HealthLevel.Warning, $"额度为 {Ui.Relative(oldest)}的读数 · 非实时");
        else (level, text) = (HealthLevel.Ok, "已连接本地数据源 · 实时更新");
        _footer.Children.Add(Ui.Dot(Ui.Health(level), 6));
        var t = Ui.Text(text, 10.5, secondary: true); Grid.SetColumn(t, 1); _footer.Children.Add(t);
        var gear = Ui.IconButton("", "设置", () => App.Current.OpenSettings());
        gear.Background = new SolidColorBrush(Colors.Transparent);
        Grid.SetColumn(gear, 2); _footer.Children.Add(gear);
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
                p.Children.Add(QuotaBar(acc.Windows[i], now));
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

    private static UIElement QuotaBar(QuotaWindow w, DateTimeOffset now)
    {
        var awaiting = w.IsAwaitingUpdate(now);
        var stale = w.IsStale(now);     // older than FreshFor (30 min for 5 h, 3 h for weekly): shown grey with its age
        var level = awaiting || stale ? HealthLevel.Unknown : EnumText.ForRemaining(w.RemainingPercent);
        var c = Ui.Health(level);
        var p = new StackPanel { Spacing = 4 };
        var top = new Grid();
        top.ColumnDefinitions.Add(new ColumnDefinition()); top.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        top.Children.Add(Ui.Text(w.Label, 11.5, FontWeights.Medium));
        var right = awaiting ? Ui.Text("等待更新", 11, FontWeights.Medium, secondary: true)
                  : Ui.Text($"剩余 {Math.Round(w.RemainingPercent)}%", 12.5, FontWeights.Bold, color: stale ? null : c, secondary: stale);
        Grid.SetColumn(right, 1); top.Children.Add(right);
        p.Children.Add(top);
        p.Children.Add(Ui.Bar(awaiting ? 0 : w.RemainingPercent / 100, c, 6));
        var bottom = new Grid();
        bottom.ColumnDefinitions.Add(new ColumnDefinition()); bottom.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        bottom.Children.Add(Ui.Text(w.ResetsAt is { } r
            ? (awaiting ? $"已于 {Ui.Clock(r)} 重置，等待新数据" : $"{Ui.Countdown(r, now)} · {Ui.Clock(r)}")
            : (w.Source == QuotaDataSource.ClaudeDesktopLocalHistory ? "Desktop 不记录重置时间" : "重置时间未知"), 9.5, secondary: true));
        var used = Ui.Text(stale ? $"{Ui.Relative(w.ObservedAt)}读数 · 已用 {Math.Round(w.UsedPercent)}%" : $"已用 {Math.Round(w.UsedPercent)}%", 9.5, secondary: true);
        Grid.SetColumn(used, 1); bottom.Children.Add(used);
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

    // ── billing ────────────────────────────────────────────────────────────

    private MonthBilling? _bill;
    private List<MonthSummary> _history = new();
    private string? _loadedKey;

    private enum BillRange { Today, Week, Month30, CalendarMonth, Custom }
    private BillRange _range = BillRange.CalendarMonth;
    private DateTimeOffset _customFrom = new(DateTime.Today.AddDays(-6));
    private DateTimeOffset _customTo = new(DateTime.Today);
    private RangeReport? _report;
    private string? _reportKey;

    private UIElement RangePills()
    {
        var g = new Grid { Padding = new Thickness(2), CornerRadius = new CornerRadius(12), Background = Ui.Brush(Ui.Fill(0.05)) };
        var items = new[] { ("今日", BillRange.Today), ("7 天", BillRange.Week), ("30 天", BillRange.Month30), ("按月", BillRange.CalendarMonth), ("自定义", BillRange.Custom) };
        for (int i = 0; i < items.Length; i++)
        {
            g.ColumnDefinitions.Add(new ColumnDefinition());
            var on = items[i].Item2 == _range; var target = items[i].Item2;
            var pill = new Border { CornerRadius = new CornerRadius(10), Padding = new Thickness(0, 3, 0, 3),
                                    Background = on ? Ui.Brush(Ui.Dark ? Color.FromArgb(36, 255, 255, 255) : Color.FromArgb(220, 255, 255, 255)) : new SolidColorBrush(Colors.Transparent),
                                    Child = Ui.Text(items[i].Item1, 11, on ? FontWeights.SemiBold : FontWeights.Normal, color: on ? Ui.CoralDeep : null, secondary: !on, center: true) };
            var b = Ui.Plain(pill, () => { _range = target; _expanded = false; Rebuild(); });
            Grid.SetColumn(b, i); g.Children.Add(b);
        }
        return g;
    }

    private void BillingSection()
    {
        _body.Children.Add(RangePills());
        if (_range != BillRange.CalendarMonth) { RangeSection(); return; }
        var key = $"{Family}:{_month}";
        if (_loadedKey != key)
        {
            _loadedKey = key;
            _bill = null;
            App.Current.Engine.Billing(Family, _month, (b, h) => App.Current.RunOnUI(() =>
            {
                if (_loadedKey != key) return;
                _bill = b; _history = h; Rebuild();
            }));
        }

        // Month hero (warm tinted card)
        var hero = new StackPanel { Spacing = 7 };
        var nav = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        nav.Children.Add(Ui.IconButton("", "上个月", () => Shift(-1)));
        nav.Children.Add(Ui.Text($"{Ui.MonthTitle(_month)} · 花费", 12, FontWeights.Medium, secondary: true));
        var next = Ui.IconButton("", "下个月", () => Shift(1));
        next.IsEnabled = string.CompareOrdinal(_month, DateTime.Now.ToString("yyyy-MM", CultureInfo.InvariantCulture)) < 0;
        nav.Children.Add(next);
        foreach (var b in nav.Children.OfType<Button>()) { b.Width = 22; b.Height = 22; b.Background = new SolidColorBrush(Colors.Transparent); }
        hero.Children.Add(nav);
        hero.Children.Add(Ui.Text(Ui.Usd(_bill?.TotalCostUSD ?? 0), 26, FontWeights.SemiBold, color: Ui.Coral));
        var tiles = new Grid { ColumnSpacing = 6 };
        var cells = new[] { ("日均", Ui.Usd(_bill?.AverageDailyCostUSD ?? 0)), ("活跃天数", $"{_bill?.ActiveDays ?? 0} 天"), ("最高一天", _bill?.PeakDay is { } pk ? Ui.Usd(pk.CostUSD) : "—") };
        for (int i = 0; i < cells.Length; i++)
        {
            tiles.ColumnDefinitions.Add(new ColumnDefinition());
            var tile = Ui.StatTile(cells[i].Item1, cells[i].Item2);
            Grid.SetColumn(tile, i); tiles.Children.Add(tile);
        }
        hero.Children.Add(tiles);
        hero.Children.Add(Ui.Text($"按 API 标价折算 · {Ui.Tokens(_bill?.Tokens.Total ?? 0)} tokens", 10.5, secondary: true));
        _body.Children.Add(Ui.Card(hero, 12, Ui.Coral));

        var days = _bill?.Days ?? new();
        int dim = DateTime.DaysInMonth(int.Parse(_month[..4]), int.Parse(_month[5..]));
        var points = days.Select(d => new CostPoint(int.Parse(d.Day.AsSpan(8)) - 1, Ui.DayLabel(d.Day), d.CostUSD)).ToArray();
        var ticks = new[] { 1, 8, 15, 22, dim }.Select(day => (day - 1, $"{day}日"));
        _body.Children.Add(CostChart("每日花费", points, dim, ticks));

        // Daily detail (collapsible, 4 rows by default)
        var active = days.Where(d => d.Tokens.Total > 0).Reverse().ToList();
        var detail = new StackPanel { Spacing = 2 };
        detail.Children.Add(Ui.Text("每日明细", 12.5, FontWeights.SemiBold));
        detail.Children.Add(Ui.CardDivider());
        int idx = 0;
        foreach (var d in _expanded ? active : active.Take(4).ToList())
        {
            var row = new Grid { Padding = new Thickness(8, 5, 8, 5), CornerRadius = new CornerRadius(8),
                                 Background = idx++ % 2 == 0 ? Ui.Brush(Ui.Dark ? Color.FromArgb(14, 255, 255, 255) : Color.FromArgb(140, 255, 255, 255)) : new SolidColorBrush(Colors.Transparent) };
            row.ColumnDefinitions.Add(new ColumnDefinition()); row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(60) }); row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(64) });
            row.Children.Add(Ui.Text(Ui.DayLabel(d.Day), 11.5, FontWeights.Medium));
            var tk = Ui.Text(Ui.Tokens(d.Tokens.Total), 11, secondary: true, right: true); Grid.SetColumn(tk, 1); row.Children.Add(tk);
            var c = Ui.Text(Ui.Usd(d.CostUSD), 11.5, FontWeights.SemiBold, color: Ui.Coral, right: true); Grid.SetColumn(c, 2); row.Children.Add(c);
            detail.Children.Add(row);
        }
        if (active.Count == 0) detail.Children.Add(Ui.Text("本月暂无用量", 11.5, secondary: true));
        if (active.Count > 4)
        {
            var toggle = Ui.Text(_expanded ? "收起明细 ⌃" : $"展开全部 {active.Count} 天 ⌄", 10.5, FontWeights.Medium, color: Ui.CoralDeep, center: true);
            var tb = Ui.Plain(toggle, () => { _expanded = !_expanded; Rebuild(); });
            tb.Margin = new Thickness(0, 2, 0, 0);
            detail.Children.Add(tb);
        }
        _body.Children.Add(Ui.Card(detail, 12));

        // Monthly summary (3 rows, selected month highlighted)
        var hist = new StackPanel { Spacing = 2 };
        hist.Children.Add(Ui.Text("每月汇总", 12.5, FontWeights.SemiBold));
        hist.Children.Add(Ui.CardDivider());
        foreach (var m in _history.Take(3))
        {
            var on = m.Month == _month;
            var row = new Grid { Padding = new Thickness(8, 6, 8, 6), CornerRadius = new CornerRadius(9),
                                 Background = on ? Ui.Brush(Ui.Dark ? Color.FromArgb(28, 255, 255, 255) : Color.FromArgb(200, 255, 255, 255)) : new SolidColorBrush(Colors.Transparent) };
            row.ColumnDefinitions.Add(new ColumnDefinition()); row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(70) });
            row.Children.Add(Ui.Text(Ui.MonthTitle(m.Month), 11.5, on ? FontWeights.SemiBold : FontWeights.Medium));
            var tk = Ui.Text(Ui.Tokens(m.Tokens), 11, secondary: true); Grid.SetColumn(tk, 1); row.Children.Add(tk);
            var c = Ui.Text(Ui.Usd(m.CostUSD), 11.5, FontWeights.SemiBold, color: Ui.Coral, right: true); Grid.SetColumn(c, 2); row.Children.Add(c);
            var month = m.Month;
            hist.Children.Add(Ui.Plain(row, () => { _month = month; _expanded = false; Rebuild(); }));
        }
        if (_history.Count == 0) hist.Children.Add(Ui.Text("暂无历史", 11.5, secondary: true));
        _body.Children.Add(Ui.Card(hist, 12));
    }

    private void RangeSection()
    {
        var now = DateTimeOffset.Now;
        var today = new DateTimeOffset(DateTime.Today);
        DateTimeOffset from, to; UsageGranularity g; string title;
        switch (_range)
        {
            case BillRange.Today: from = today; to = now; g = UsageGranularity.Hour; title = "今日"; break;
            case BillRange.Week: from = today.AddDays(-6); to = now; g = UsageGranularity.Day; title = "近 7 天"; break;
            case BillRange.Month30: from = today.AddDays(-29); to = now; g = UsageGranularity.Day; title = "近 30 天"; break;
            default:
                from = new DateTimeOffset(_customFrom.Date); to = new DateTimeOffset(_customTo.Date.AddDays(1)); if (to > now) to = now;
                if (from < to.AddDays(-366)) from = to.AddDays(-366);
                g = (to - from).TotalDays <= 2 ? UsageGranularity.Hour : UsageGranularity.Day;
                title = $"{_customFrom:M/d} – {_customTo:M/d}";
                var pick = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
                var a = new CalendarDatePicker { Date = _customFrom, MaxDate = _customTo, FontSize = 11 };
                var b = new CalendarDatePicker { Date = _customTo, MinDate = _customFrom, MaxDate = DateTimeOffset.Now, FontSize = 11 };
                a.DateChanged += (_, e) => { if (e.NewDate is { } d) { _customFrom = d; Rebuild(); } };
                b.DateChanged += (_, e) => { if (e.NewDate is { } d) { _customTo = d; Rebuild(); } };
                pick.Children.Add(a); pick.Children.Add(Ui.Text("至", 11, secondary: true)); pick.Children.Add(b);
                _body.Children.Add(Ui.Card(pick, 10));
                break;
        }
        var customEnd = _range == BillRange.Custom ? _customTo.Date : (DateTime?)null;
        var key = $"{Family}:{_range}:{from:O}:{g}:{customEnd:O}";
        if (_reportKey != key)
        {
            _reportKey = key;
            _report = null;
            App.Current.Engine.Range(Family, from, to, g, r => App.Current.RunOnUI(() =>
            {
                if (_reportKey != key) return;
                _report = r; Rebuild();
            }));
        }
        var rep = _report;
        bool hourly = rep?.Granularity == UsageGranularity.Hour;
        string HourLabel(DateTimeOffset d) => d.ToLocalTime().ToString("HH:00");

        var hero = new StackPanel { Spacing = 7 };
        hero.Children.Add(Ui.Text($"{title} · 花费", 12, FontWeights.Medium, secondary: true));
        hero.Children.Add(Ui.Text(Ui.Usd(rep?.TotalCostUSD ?? 0), 26, FontWeights.SemiBold, color: Ui.Coral));
        var cells = hourly
            ? new[] { ("活跃时段", $"{rep?.ActiveBuckets ?? 0} 小时"), ("时均", Ui.Usd(rep?.AveragePerActiveUSD ?? 0)), ("最高时段", rep?.Peak is { } p1 ? $"{HourLabel(p1.Start)} {Ui.Usd(p1.CostUSD)}" : "—") }
            : new[] { ("日均", Ui.Usd(rep?.AveragePerActiveUSD ?? 0)), ("活跃天数", $"{rep?.ActiveBuckets ?? 0} 天"), ("最高一天", rep?.Peak is { } p2 ? Ui.Usd(p2.CostUSD) : "—") };
        var tiles = new Grid { ColumnSpacing = 6 };
        for (int i = 0; i < cells.Length; i++)
        {
            tiles.ColumnDefinitions.Add(new ColumnDefinition());
            var tile = Ui.StatTile(cells[i].Item1, cells[i].Item2);
            Grid.SetColumn(tile, i); tiles.Children.Add(tile);
        }
        hero.Children.Add(tiles);
        hero.Children.Add(Ui.Text($"按 API 标价折算 · {Ui.Tokens(rep?.Tokens.Total ?? 0)} tokens · {rep?.Tokens.Requests ?? 0} 次请求", 10.5, secondary: true, trim: true));
        _body.Children.Add(Ui.Card(hero, 12, Ui.Coral));

        var buckets = rep?.Buckets ?? new();
        var points = buckets.Select((b, i) => new CostPoint(i,
            hourly ? $"{b.Start.ToLocalTime():M/d HH}:00" : Ui.DayLabel(b.Key), b.CostUSD)).ToArray();
        var ticks = Enumerable.Empty<(int, string)>();
        if (buckets.Count > 0)
        {
            int last = buckets.Count - 1;
            ticks = new[] { 0, last / 3, last * 2 / 3, last }.Distinct().Select(i =>
                (i, buckets[i].Start.ToLocalTime().ToString(hourly ? "H时" : "M/d", CultureInfo.InvariantCulture)));
        }
        _body.Children.Add(CostChart(hourly ? "每小时花费" : "每日花费", points, buckets.Count, ticks));

        if (rep is { ByModel.Count: > 0 })
        {
            var mp = new StackPanel { Spacing = 5 };
            mp.Children.Add(Ui.Text("模型分布", 12.5, FontWeights.SemiBold));
            mp.Children.Add(Ui.CardDivider());
            var totalTokens = Math.Max(1, rep.ByModel.Sum(m => m.Tokens.Total));
            foreach (var m in rep.ByModel.Take(3))
            {
                var row = new Grid { ColumnSpacing = 8 };
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(96) }); row.ColumnDefinitions.Add(new ColumnDefinition()); row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(64) });
                row.Children.Add(Ui.Text(m.Model, 10.5, trim: true));
                var bar = Ui.Bar((double)m.Tokens.Total / totalTokens, Ui.Coral, 5); bar.VerticalAlignment = VerticalAlignment.Center;
                Grid.SetColumn(bar, 1); row.Children.Add(bar);
                var c = Ui.Text(Ui.Usd(m.CostUSD), 10.5, secondary: true, right: true); Grid.SetColumn(c, 2); row.Children.Add(c);
                mp.Children.Add(row);
            }
            _body.Children.Add(Ui.Card(mp, 12));
        }

        var active = buckets.Where(b => b.Tokens.Total > 0).Reverse().ToList();
        var detail = new StackPanel { Spacing = 2 };
        detail.Children.Add(Ui.Text(hourly ? "时段明细" : "每日明细", 12.5, FontWeights.SemiBold));
        detail.Children.Add(Ui.CardDivider());
        int idx = 0;
        foreach (var bk in _expanded ? active : active.Take(4).ToList())
        {
            var row = new Grid { Padding = new Thickness(8, 5, 8, 5), CornerRadius = new CornerRadius(8),
                                 Background = idx++ % 2 == 0 ? Ui.Brush(Ui.Dark ? Color.FromArgb(14, 255, 255, 255) : Color.FromArgb(140, 255, 255, 255)) : new SolidColorBrush(Colors.Transparent) };
            row.ColumnDefinitions.Add(new ColumnDefinition()); row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(60) }); row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(64) });
            row.Children.Add(Ui.Text(hourly ? $"{HourLabel(bk.Start)}–{HourLabel(bk.Start.AddHours(1))}" : Ui.DayLabel(bk.Key), 11.5, FontWeights.Medium));
            var tk = Ui.Text(Ui.Tokens(bk.Tokens.Total), 11, secondary: true, right: true); Grid.SetColumn(tk, 1); row.Children.Add(tk);
            var c = Ui.Text(Ui.Usd(bk.CostUSD), 11.5, FontWeights.SemiBold, color: Ui.Coral, right: true); Grid.SetColumn(c, 2); row.Children.Add(c);
            detail.Children.Add(row);
        }
        if (active.Count == 0) detail.Children.Add(Ui.Text("这段时间暂无用量", 11.5, secondary: true));
        if (active.Count > 4)
            detail.Children.Add(Ui.Plain(Ui.Text(_expanded ? "收起明细 ⌃" : $"展开全部 {active.Count} 项 ⌄", 10.5, FontWeights.Medium, color: Ui.CoralDeep, center: true),
                                         () => { _expanded = !_expanded; Rebuild(); }));
        _body.Children.Add(Ui.Card(detail, 12));
    }

    private sealed record CostPoint(int Slot, string Label, double Cost);

    private static Border CostChart(string title, IReadOnlyList<CostPoint> points, int slotCount, IEnumerable<(int Slot, string Label)> ticks)
    {
        const double plotHeight = 76, edgePadding = 15;
        int slots = Math.Max(1, slotCount);
        double max = Math.Max(0.02, points.Select(p => p.Cost).DefaultIfEmpty(0).Max());
        var chart = new Grid { ColumnSpacing = 6, RowSpacing = 4 };
        chart.ColumnDefinitions.Add(new ColumnDefinition());
        chart.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        chart.RowDefinitions.Add(new RowDefinition { Height = new GridLength(plotHeight) });
        chart.RowDefinitions.Add(new RowDefinition { Height = new GridLength(14) });

        var bars = new Grid { Margin = new Thickness(edgePadding, 0, edgePadding, 0) };
        for (int i = 0; i < slots; i++) bars.ColumnDefinitions.Add(new ColumnDefinition());
        var fill = Ui.Gradient(Color.FromArgb(220, 222, 118, 88), Color.FromArgb(115, 222, 118, 88), vertical: true);
        foreach (var point in points.Where(p => p.Cost > 0))
        {
            var cell = new Grid { Background = Ui.Brush(Colors.Transparent) };
            cell.Children.Add(new Border
            {
                HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Bottom,
                MaxWidth = 5, Width = Math.Min(5, 170.0 / slots), Height = Math.Max(1, plotHeight * point.Cost / max),
                CornerRadius = new CornerRadius(2, 2, 0, 0), Background = fill,
            });
            ToolTipService.SetToolTip(cell, $"{point.Label}  {Ui.Usd(point.Cost)}");
            Grid.SetColumn(cell, point.Slot);
            bars.Children.Add(cell);
        }
        chart.Children.Add(bars);

        var axis = new Grid();
        foreach (var (value, alignment) in new[] { (max, VerticalAlignment.Top), (max / 2, VerticalAlignment.Center), (0d, VerticalAlignment.Bottom) })
        {
            var label = Ui.Text($"${value:0.##}", 9.5, secondary: true);
            label.VerticalAlignment = alignment;
            axis.Children.Add(label);
        }
        Grid.SetColumn(axis, 1);
        chart.Children.Add(axis);

        var strip = new Canvas();
        var labels = ticks.Select(t => (t.Slot, Text: Ui.Text(t.Label, 9.5, secondary: true))).ToArray();
        foreach (var label in labels) strip.Children.Add(label.Text);
        strip.SizeChanged += (_, e) =>
        {
            double width = Math.Max(0, e.NewSize.Width - 2 * edgePadding);
            foreach (var (slot, label) in labels)
            {
                label.Measure(new Windows.Foundation.Size(double.PositiveInfinity, 14));
                Canvas.SetLeft(label, edgePadding + (slot + 0.5) * width / slots - label.DesiredSize.Width / 2);
            }
        };
        Grid.SetRow(strip, 1);
        chart.Children.Add(strip);

        var card = new StackPanel { Spacing = 6 };
        card.Children.Add(Ui.Text(title, 12.5, FontWeights.SemiBold));
        card.Children.Add(Ui.CardDivider());
        card.Children.Add(chart);
        return Ui.Card(card);
    }

    private void Shift(int by)
    {
        var d = DateTime.ParseExact(_month, "yyyy-MM", CultureInfo.InvariantCulture).AddMonths(by);
        _month = d.ToString("yyyy-MM", CultureInfo.InvariantCulture);
        _expanded = false;
        Rebuild();
    }
}
