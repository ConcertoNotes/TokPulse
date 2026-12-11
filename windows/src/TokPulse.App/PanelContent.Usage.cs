using System.Globalization;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using TokPulse.Core;

namespace TokPulse.App;

public sealed partial class PanelContent
{
    private enum BillRange { Today, Week, Month30, CalendarMonth, Custom }
    private BillRange _range = BillRange.Week;
    private string? _cursorImportMessage;
    private bool _cursorImporting;
    private UsageMetric _metric = UsageMetric.Tokens;
    private DateTime _month = new(DateTime.Today.Year, DateTime.Today.Month, 1);
    private DateTime _customFrom = DateTime.Today.AddDays(-6);
    private DateTime _customTo = DateTime.Today;
    private bool _expanded;
    private bool _modelsExpanded;
    private RangeReport? _report;
    private bool _reportFailed;
    private List<UsageBucket> _activity = new();
    private (UsageFilter Filter, DateTimeOffset Revision)? _reportRequest;
    private (ProviderFamily? Family, DateTimeOffset Revision, DateTime Today)? _activityRequest;

    private readonly record struct UsageFilter(ProviderFamily? Family, BillRange Range, DateTime From, DateTime? Through);
    private static readonly (string, BillRange)[] Ranges =
        [("今日", BillRange.Today), ("7 天", BillRange.Week), ("30 天", BillRange.Month30), ("按月", BillRange.CalendarMonth), ("自定义", BillRange.Custom)];
    private static readonly ProviderFamily[] Sources =
    [
        ProviderFamily.Claude, ProviderFamily.Codex, ProviderFamily.Kimi, ProviderFamily.Gemini,
        ProviderFamily.Copilot, ProviderFamily.Antigravity, ProviderFamily.Cursor, ProviderFamily.Dsh,
        ProviderFamily.OpenCode, ProviderFamily.Devin,
    ];

    private UIElement SourcePicker()
    {
        var picker = new ComboBox
        {
            HorizontalAlignment = HorizontalAlignment.Stretch, FontSize = 12,
            MinHeight = 27, CornerRadius = new CornerRadius(12),
        };
        if (_billing) picker.Items.Add("全部来源 · 合计");
        foreach (var source in Sources)
        {
            var option = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 7 };
            option.Children.Add(ToolIcons.Icon(source, 16));
            option.Children.Add(Ui.Text(source.UsageName(), 12));
            var item = new ComboBoxItem { Content = option };
            AutomationProperties.SetName(item, source.UsageName());
            picker.Items.Add(item);
        }
        int offset = _billing ? 1 : 0;
        picker.SelectedIndex = Source is { } family ? Array.IndexOf(Sources, family) + offset : 0;
        AutomationProperties.SetName(picker, "数据来源");
        picker.SelectionChanged += (_, _) =>
        {
            var index = picker.SelectedIndex;
            if (index < 0) return;
            _allUsageSources = index < offset;
            if (!_allUsageSources)
            {
                App.Current.Settings.SelectedFamily = Sources[index - offset];
                App.Current.Settings.Save(App.Current.Paths.SettingsFile);
            }
            Rebuild();
            _scroll.ChangeView(null, 0, null, true);
        };
        return picker;
    }

    private void BillingSection(DateTimeOffset revision)
    {
        var now = DateTimeOffset.Now;
        var today = now.Date;
        var scope = Source;
        var from = _range switch
        {
            BillRange.Week => today.AddDays(-6),
            BillRange.Month30 => today.AddDays(-29),
            BillRange.CalendarMonth => _month,
            BillRange.Custom => _customFrom,
            _ => today,
        };
        var through = _range == BillRange.Custom ? _customTo : (DateTime?)null;
        var filter = new UsageFilter(scope, _range, from, through);
        var end = _range switch
        {
            BillRange.CalendarMonth => new DateTimeOffset(_month.AddMonths(1)),
            BillRange.Custom => new DateTimeOffset(_customTo.AddDays(1)),
            _ => now,
        };
        var g = _range == BillRange.Today || (through is { } last && (last - from).Days <= 1)
            ? UsageGranularity.Hour : UsageGranularity.Day;
        LoadUsage(filter, revision, new DateTimeOffset(from), end < now ? end : now, g);
        LoadActivity(scope, revision, today);

        if (scope == ProviderFamily.Cursor) _body.Children.Add(CursorImport());
        _body.Children.Add(UsageVisuals.Pills(Ranges, _range, range => { _range = range; Rebuild(); }));
        if (_range == BillRange.CalendarMonth) _body.Children.Add(MonthPicker(today));
        if (_range == BillRange.Custom) _body.Children.Add(CustomPicker(today));

        if (_report is not { } report)
        {
            _body.Children.Add(Ui.Card(Ui.Text(_reportFailed ? "暂时无法读取本机用量" : "正在读取本机用量…", 12, secondary: true)));
            return;
        }

        var title = _range switch
        {
            BillRange.Week => "近 7 天",
            BillRange.Month30 => "近 30 天",
            BillRange.CalendarMonth => Ui.MonthTitle(MonthKey(_month)),
            BillRange.Custom => _customFrom == _customTo ? $"{_customFrom:M/d}" : $"{_customFrom:M/d} – {_customTo:M/d}",
            _ => "今日",
        };
        _body.Children.Add(UsageSummaryCard(report, title));
        var slots = _range == BillRange.CalendarMonth ? DateTime.DaysInMonth(_month.Year, _month.Month) : report.Buckets.Count;
        _body.Children.Add(UsageVisuals.Trend(report, _metric, slots, ChartTicks(report, slots), metric => { _metric = metric; Rebuild(); }));
        if (_activity.Count > 0)
        {
            var selected = _range == BillRange.Custom && _customFrom == _customTo ? _customFrom : (DateTime?)null;
            _body.Children.Add(UsageVisuals.Heatmap(_activity, selected, SelectDay));
        }
        if (report.ByModel.Count > 0) _body.Children.Add(ModelRanking(report));
        _body.Children.Add(UsageDetails(report));
        if (_range == BillRange.CalendarMonth) _body.Children.Add(MonthHistory(report.RecentMonths));
    }

    private UIElement CursorImport()
    {
        var row = new Grid { ColumnSpacing = 8 };
        row.ColumnDefinitions.Add(new ColumnDefinition());
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.Children.Add(Ui.Text(_cursorImportMessage ?? "导入 Cursor 用量页导出的 CSV", 11, secondary: true, wrap: true));
        var button = new Button { Content = "导入 CSV", FontSize = 11, IsEnabled = !_cursorImporting };
        button.Click += async (_, _) =>
        {
            try
            {
                if (await _owner.PickCursorCsv() is not { Length: > 0 } path) return;
                _cursorImporting = true;
                _cursorImportMessage = "正在导入…";
                if (!_detached) Rebuild();
                App.Current.Engine.ImportCursor(path, message => App.Current.RunOnUI(() =>
                {
                    _cursorImporting = false;
                    _cursorImportMessage = message;
                    if (!_detached) Rebuild();
                }));
            }
            catch
            {
                _cursorImporting = false;
                _cursorImportMessage = "无法打开 CSV 文件选择器";
                if (!_detached) Rebuild();
            }
        };
        Grid.SetColumn(button, 1);
        row.Children.Add(button);
        return Ui.Card(row, 10);
    }

    private void LoadUsage(UsageFilter filter, DateTimeOffset revision, DateTimeOffset from, DateTimeOffset to, UsageGranularity g)
    {
        var key = (filter, revision);
        if (_reportRequest == key) return;
        if (_reportRequest?.Filter != filter)
        {
            _report = null;
            _reportFailed = false;
            _expanded = _modelsExpanded = false;
        }
        _reportRequest = key;
        App.Current.Engine.Range(filter.Family, from, to, g, report => App.Current.RunOnUI(() =>
        {
            if (_detached || _reportRequest != key) return;
            _report = report;
            _reportFailed = report is null;
            if (_billing) Rebuild();
        }), includeMonthSummaries: filter.Range == BillRange.CalendarMonth);
    }

    private void LoadActivity(ProviderFamily? scope, DateTimeOffset revision, DateTime today)
    {
        var key = (scope, revision, today);
        if (_activityRequest == key) return;
        if (_activityRequest?.Family != scope) _activity = new();
        _activityRequest = key;
        App.Current.Engine.RecentActivity(scope, days => App.Current.RunOnUI(() =>
        {
            if (_detached || _activityRequest != key || _activity.SequenceEqual(days)) return;
            _activity = days;
            if (_billing) Rebuild();
        }));
    }

    private UIElement UsageSummaryCard(RangeReport report, string title)
    {
        bool tokenMode = _metric == UsageMetric.Tokens;
        bool hourly = report.Granularity == UsageGranularity.Hour;
        bool hasEstimate = report.UnpricedModels.Count < report.ByModel.Count || report.UnpricedModels.Count == 0;
        string cost = hasEstimate ? Ui.Usd(report.TotalCostUSD) : "—";
        var total = report.Tokens.Total;
        var stack = new StackPanel { Spacing = 6 };
        stack.Children.Add(UsageVisuals.Pulse(
            $"{title} · {(tokenMode ? "Token" : "API 等值费用")}",
            tokenMode ? Ui.Tokens(total) : cost,
            tokenMode ? $"{report.Tokens.Requests} 条用量记录" : "按 API 标价折算",
            tokenMode ? $"估算费用 {cost}" : $"{Ui.Tokens(total)} Token"));

        var tiles = new Grid { ColumnSpacing = 6 };
        var peak = report.Buckets.Select(bucket => bucket.Tokens.Total).DefaultIfEmpty(0).Max();
        string peakLabel = tokenMode ? (peak > 0 ? Ui.Tokens(peak) : "—")
            : report.Peak is { } p ? Ui.Usd(p.CostUSD) : "—";
        string average = tokenMode ? Ui.Tokens(total / Math.Max(1, report.ActiveBuckets))
            : hasEstimate ? Ui.Usd(report.AveragePerActiveUSD) : "—";
        var cells = new[]
        {
            (hourly ? "活跃小时" : "活跃天数", $"{report.ActiveBuckets} {(hourly ? "小时" : "天")}"),
            (hourly ? "活跃时均" : "活跃日均", average),
            (hourly ? "最高时段" : "最高一天", peakLabel),
        };
        for (int i = 0; i < cells.Length; i++)
        {
            tiles.ColumnDefinitions.Add(new ColumnDefinition());
            var tile = Ui.StatTile(cells[i].Item1, cells[i].Item2);
            Grid.SetColumn(tile, i);
            tiles.Children.Add(tile);
        }
        stack.Children.Add(tiles);
        if (report.UnpricedModels.Count > 0)
        {
            var note = Ui.Text($"{report.UnpricedModels.Count} 个模型缺少标价，未计入费用", 10.5, secondary: true);
            ToolTipService.SetToolTip(note, string.Join("、", report.UnpricedModels));
            stack.Children.Add(note);
        }
        return stack;
    }

    private UIElement MonthPicker(DateTime today)
    {
        var row = new Grid();
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition());
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var prev = Ui.IconButton("", "上个月", () => { _month = _month.AddMonths(-1); Rebuild(); });
        var title = Ui.Text(Ui.MonthTitle(MonthKey(_month)), 11.5, FontWeights.Medium, secondary: true, center: true);
        var next = Ui.IconButton("", "下个月", () => { _month = _month.AddMonths(1); Rebuild(); });
        next.IsEnabled = _month.AddMonths(1) <= today;
        Grid.SetColumn(title, 1);
        Grid.SetColumn(next, 2);
        row.Children.Add(prev);
        row.Children.Add(title);
        row.Children.Add(next);
        return row;
    }

    private UIElement CustomPicker(DateTime today)
    {
        var endLimit = _customFrom.AddDays(365);
        var from = new CalendarDatePicker
        {
            Date = new DateTimeOffset(_customFrom), MinDate = new DateTimeOffset(_customTo.AddDays(-365)),
            MaxDate = new DateTimeOffset(_customTo), FontSize = 11, MinWidth = 0, HorizontalAlignment = HorizontalAlignment.Stretch,
        };
        var to = new CalendarDatePicker
        {
            Date = new DateTimeOffset(_customTo), MinDate = new DateTimeOffset(_customFrom),
            MaxDate = new DateTimeOffset(endLimit < today ? endLimit : today), FontSize = 11, MinWidth = 0, HorizontalAlignment = HorizontalAlignment.Stretch,
        };
        from.DateChanged += (_, e) =>
        {
            if (e.NewDate is { } d && d.Date != _customFrom) { _customFrom = d.Date; Rebuild(); }
        };
        to.DateChanged += (_, e) =>
        {
            if (e.NewDate is { } d && d.Date != _customTo) { _customTo = d.Date; Rebuild(); }
        };
        AutomationProperties.SetName(from, "起始日期");
        AutomationProperties.SetName(to, "结束日期");
        var row = new Grid { ColumnSpacing = 6 };
        row.ColumnDefinitions.Add(new ColumnDefinition());
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition());
        var separator = Ui.Text("至", 11, secondary: true);
        Grid.SetColumn(separator, 1);
        Grid.SetColumn(to, 2);
        row.Children.Add(from);
        row.Children.Add(separator);
        row.Children.Add(to);
        return Ui.Card(row, 10);
    }

    private void SelectDay(DateTime day)
    {
        _customFrom = _customTo = day;
        _range = BillRange.Custom;
        Rebuild();
        _scroll.ChangeView(null, 0, null, true);
    }

    private IEnumerable<(int, string)> ChartTicks(RangeReport report, int slots)
    {
        if (_range == BillRange.CalendarMonth) return new[] { 1, 8, 15, 22, slots }.Select(day => (day - 1, $"{day}日"));
        if (slots == 0) return [];
        var format = report.Granularity == UsageGranularity.Hour ? "H时" : "M/d";
        int last = slots - 1;
        return new[] { 0, last / 3, last * 2 / 3, last }.Distinct().Select(i => (i, report.Buckets[i].Start.ToString(format, CultureInfo.InvariantCulture)));
    }

    private UIElement ModelRanking(RangeReport report)
    {
        bool tokenMode = _metric == UsageMetric.Tokens;
        double Value(ModelUsage model) => tokenMode ? model.Tokens.Total : model.CostUSD;
        var models = report.ByModel.OrderByDescending(Value).ThenBy(model => model.Model, StringComparer.Ordinal).ToArray();
        var total = models.Sum(Value);
        var ranking = TitledList("模型排行");
        foreach (var model in models.Take(_modelsExpanded ? models.Length : 3))
        {
            var row = new Grid { ColumnSpacing = 8 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(100) });
            row.ColumnDefinitions.Add(new ColumnDefinition());
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(58) });
            var name = Ui.Text(model.Model, 11, trim: true);
            ToolTipService.SetToolTip(name, model.Model);
            row.Children.Add(name);

            var share = total > 0 ? Value(model) / total : 0;
            var bar = Ui.Bar(share, Ui.Coral, 4);
            bar.VerticalAlignment = VerticalAlignment.Center;
            Grid.SetColumn(bar, 1);
            row.Children.Add(bar);

            var value = tokenMode ? Ui.Tokens(model.Tokens.Total)
                : report.UnpricedModels.Contains(model.Model) && model.CostUSD == 0 ? "—" : Ui.Usd(model.CostUSD);
            var number = Ui.Text(value, 11, secondary: true, trim: true, right: true);
            if (total > 0) ToolTipService.SetToolTip(number, $"{share:P1}");
            Grid.SetColumn(number, 2);
            row.Children.Add(number);
            ranking.Children.Add(row);
        }
        if (models.Length > 3)
            ranking.Children.Add(ExpandButton(_modelsExpanded, $"展开全部 {models.Length} 个模型", () => { _modelsExpanded = !_modelsExpanded; Rebuild(); }));
        return Ui.Card(ranking);
    }

    private UIElement UsageDetails(RangeReport report)
    {
        bool hourly = report.Granularity == UsageGranularity.Hour;
        var rows = report.Buckets.Where(bucket => bucket.Tokens.Total > 0).Reverse().ToList();
        var detail = TitledList(hourly ? "时段明细" : "每日明细");
        foreach (var bucket in rows.Take(_expanded ? rows.Count : 4))
            detail.Children.Add(HistoryRow(UsageVisuals.BucketLabel(bucket, hourly), bucket.Tokens.Total, bucket.CostUSD));
        if (rows.Count == 0) detail.Children.Add(Ui.Text("这段时间暂无用量", 11.5, secondary: true));
        if (rows.Count > 4)
            detail.Children.Add(ExpandButton(_expanded, $"展开全部 {rows.Count} 项", () => { _expanded = !_expanded; Rebuild(); }));
        return Ui.Card(detail);
    }

    private UIElement MonthHistory(List<MonthSummary> months)
    {
        var history = TitledList("每月汇总");
        foreach (var month in months.Take(3))
        {
            var row = HistoryRow(Ui.MonthTitle(month.Month), month.Tokens, month.CostUSD);
            history.Children.Add(Ui.Plain(row, () =>
            {
                _month = DateTime.ParseExact(month.Month, "yyyy-MM", CultureInfo.InvariantCulture);
                Rebuild();
                _scroll.ChangeView(null, 0, null, true);
            }));
        }
        if (months.Count == 0) history.Children.Add(Ui.Text("暂无历史", 11.5, secondary: true));
        return Ui.Card(history);
    }

    private static UIElement HistoryRow(string label, long tokens, double cost)
    {
        var row = new Grid { ColumnSpacing = 6, Padding = new Thickness(0, 3, 0, 3) };
        row.ColumnDefinitions.Add(new ColumnDefinition());
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(60) });
        row.Children.Add(Ui.Text(label, 11.5, FontWeights.Medium, trim: true));
        var quantity = Ui.Text(Ui.Tokens(tokens), 11, secondary: true, right: true);
        var estimate = Ui.Text(Ui.Usd(cost), 11, FontWeights.Medium, color: Ui.CoralDeep, right: true);
        Grid.SetColumn(quantity, 1);
        Grid.SetColumn(estimate, 2);
        row.Children.Add(quantity);
        row.Children.Add(estimate);
        return row;
    }

    private static StackPanel TitledList(string title)
    {
        var panel = new StackPanel { Spacing = 7 };
        panel.Children.Add(Ui.Text(title, 12.5, FontWeights.SemiBold));
        panel.Children.Add(Ui.CardDivider());
        return panel;
    }

    private static UIElement ExpandButton(bool expanded, string title, Action action) =>
        Ui.Plain(Ui.Text(expanded ? "收起 ⌃" : $"{title} ⌄", 10.5, FontWeights.Medium, center: true), action);

    private static string MonthKey(DateTime month) => month.ToString("yyyy-MM", CultureInfo.InvariantCulture);
}
