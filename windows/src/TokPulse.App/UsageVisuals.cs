using System.Globalization;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Shapes;
using TokPulse.Core;
using Windows.UI;
using Windows.UI.ViewManagement;

namespace TokPulse.App;

internal enum UsageMetric { Tokens, Cost }

internal static class UsageVisuals
{
    private static readonly (string Label, UsageMetric Metric)[] Metrics = [("Token", UsageMetric.Tokens), ("费用", UsageMetric.Cost)];
    private static readonly (string Label, Color Color, Func<TokenCounts, long> Amount)[] Parts =
    [
        ("输入", Color.FromArgb(255, 89, 133, 184), t => t.Input),
        ("缓存读取", Ui.Health(HealthLevel.Ok), t => t.CacheRead),
        ("缓存写入", Ui.Health(HealthLevel.Warning), t => t.CacheWrite),
        ("输出", Ui.Coral, t => t.Output),
    ];
    private static readonly double[] HeatShades = [0.25, 0.46, 0.72, 1.0];

    public static Grid Pills<T>(IReadOnlyList<(string Label, T Value)> items, T selected, Action<T> onSelect) where T : struct
    {
        var group = new Grid { ColumnSpacing = 2, Padding = new Thickness(2), CornerRadius = new CornerRadius(12), Background = Ui.Brush(Ui.Fill(0.06)) };
        for (int i = 0; i < items.Count; i++)
        {
            var (label, value) = items[i];
            bool on = EqualityComparer<T>.Default.Equals(value, selected);
            var pill = new Border
            {
                CornerRadius = new CornerRadius(10), Padding = new Thickness(0, 4, 0, 4),
                Background = Ui.Brush(on ? Color.FromArgb((byte)(Ui.Dark ? 36 : 220), 255, 255, 255) : Colors.Transparent),
                Child = Ui.Text(label, 11, on ? FontWeights.SemiBold : FontWeights.Normal, secondary: !on, center: true),
            };
            var button = Ui.Plain(pill, () => { if (!on) onSelect(value); });
            group.ColumnDefinitions.Add(new ColumnDefinition());
            Grid.SetColumn(button, i);
            group.Children.Add(button);
        }
        return group;
    }

    public static Border Trend(RangeReport report, UsageMetric metric, int slots, IEnumerable<(int Slot, string Label)> ticks, Action<UsageMetric> setMetric)
    {
        bool tokenMode = metric == UsageMetric.Tokens;
        bool hourly = report.Granularity == UsageGranularity.Hour;
        var card = new StackPanel { Spacing = 8 };
        var title = new Grid { ColumnSpacing = 6 };
        title.ColumnDefinitions.Add(new ColumnDefinition());
        title.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(104) });
        var pills = Pills(Metrics, metric, setMetric);
        Grid.SetColumn(pills, 1);
        title.Children.Add(Ui.Text(hourly ? "每小时趋势" : "每日趋势", 12.5, FontWeights.SemiBold));
        title.Children.Add(pills);
        card.Children.Add(title);
        card.Children.Add(Ui.CardDivider());

        var legend = new Grid { ColumnSpacing = 5 };
        var legendValues = new List<TextBlock>();
        if (tokenMode)
        {
            for (int i = 0; i < Parts.Length; i++)
            {
                var part = Parts[i];
                var line = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 3 };
                line.Children.Add(Ui.Dot(part.Color, 6));
                line.Children.Add(Ui.Text(part.Label, 10, secondary: true));
                var value = Ui.Text(Ui.Tokens(part.Amount(report.Tokens)), 10, FontWeights.Medium);
                legendValues.Add(value);
                var item = new StackPanel { Spacing = 4 };
                item.Children.Add(line);
                item.Children.Add(value);
                Grid.SetColumn(item, i);
                legend.ColumnDefinitions.Add(new ColumnDefinition());
                legend.Children.Add(item);
            }
        }

        double maximum = report.Buckets.Select(bucket => tokenMode ? (double)bucket.Tokens.Total : bucket.CostUSD).DefaultIfEmpty(0).Max();
        if (maximum > 0)
        {
            var detail = new Grid { ColumnSpacing = 8 };
            detail.ColumnDefinitions.Add(new ColumnDefinition());
            detail.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var date = Ui.Text("", 10.5, secondary: true);
            var value = Ui.Text("", 10.5, FontWeights.SemiBold, right: true);
            Grid.SetColumn(value, 1);
            detail.Children.Add(date);
            detail.Children.Add(value);

            var readout = new Border
            {
                Child = detail, Padding = new Thickness(6, 3, 6, 3), CornerRadius = new CornerRadius(5),
                VerticalAlignment = VerticalAlignment.Top, HorizontalAlignment = HorizontalAlignment.Left,
                Background = Ui.Brush(Ui.Dark ? Color.FromArgb(250, 40, 36, 46) : Colors.White),
                BorderBrush = Ui.Brush(Ui.Fill(0.18)), BorderThickness = new Thickness(1),
                IsHitTestVisible = false, Visibility = Visibility.Collapsed,
            };
            var plot = new Grid();
            plot.Children.Add(TrendPlot(report.Buckets, hourly, tokenMode, slots, maximum * 1.10, ticks, bucket =>
            {
                readout.Visibility = bucket is null ? Visibility.Collapsed : Visibility.Visible;
                date.Text = bucket is null ? "" : BucketLabel(bucket, hourly);
                value.Text = bucket is null ? "" : tokenMode ? $"{bucket.Tokens.Total:N0} Token" : Ui.Usd(bucket.CostUSD);
                for (int i = 0; i < legendValues.Count; i++)
                {
                    var amount = Parts[i].Amount(bucket?.Tokens ?? report.Tokens);
                    legendValues[i].Text = Ui.Tokens(amount);
                    ToolTipService.SetToolTip(legendValues[i], $"{Parts[i].Label} · {amount:N0} Token");
                }
            }));
            plot.Children.Add(readout);
            card.Children.Add(plot);
        }
        else
        {
            var empty = Ui.Text(tokenMode ? "这段时间暂无 Token 用量" : "这段时间暂无费用估算", 11.5, secondary: true, center: true);
            empty.Height = 94;
            card.Children.Add(empty);
        }
        if (tokenMode)
        {
            card.Children.Add(Ui.CardDivider());
            card.Children.Add(legend);
        }
        return Ui.Card(card);
    }

    private static Grid TrendPlot(List<UsageBucket> buckets, bool hourly, bool tokens, int slots, double maximum,
                                  IEnumerable<(int Slot, string Label)> ticks, Action<UsageBucket?> select)
    {
        const double height = 88, edge = 11;
        var chart = new Grid { ColumnSpacing = 6, RowSpacing = 4 };
        chart.ColumnDefinitions.Add(new ColumnDefinition());
        chart.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        chart.RowDefinitions.Add(new RowDefinition { Height = new GridLength(height) });
        chart.RowDefinitions.Add(new RowDefinition { Height = new GridLength(14) });

        var bars = new Grid { Margin = new Thickness(edge, 0, edge, 0) };
        for (int i = 0; i < slots; i++) bars.ColumnDefinitions.Add(new ColumnDefinition());
        var axis = new Grid();
        foreach (var (value, alignment) in new[] { (maximum, VerticalAlignment.Top), (maximum / 2, VerticalAlignment.Center), (0d, VerticalAlignment.Bottom) })
        {
            var rule = new Rectangle { Height = 1, Fill = Ui.Brush(Ui.Fill(0.10)), VerticalAlignment = alignment, IsHitTestVisible = false };
            bars.Children.Add(rule);
            Grid.SetColumnSpan(rule, slots);
            var label = Ui.Text(tokens ? Ui.Tokens((long)Math.Round(value)) : "$" + value.ToString("0.##", CultureInfo.InvariantCulture), 9.5, secondary: true);
            label.VerticalAlignment = alignment;
            axis.Children.Add(label);
        }
        var costBrush = Ui.BrandBrush();
        var tokenBrushes = Parts.Select(part => Ui.Brush(part.Color)).ToArray();
        for (int slot = 0; slot < buckets.Count; slot++)
        {
            var bucket = buckets[slot];
            var cell = new Grid { Background = Ui.Brush(Colors.Transparent) };
            double width = Math.Min(14, 175.0 / slots);
            var stack = new StackPanel { Width = width, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Bottom };
            if (tokens)
            {
                // StackPanel lays out from the top, so output is added first.
                for (int part = Parts.Length - 1; part >= 0; part--)
                {
                    long amount = Parts[part].Amount(bucket.Tokens);
                    if (amount > 0) stack.Children.Add(new Rectangle { Height = height * amount / maximum, Fill = tokenBrushes[part] });
                }
            }
            else if (bucket.CostUSD > 0)
            {
                stack.Children.Add(new Border { Height = height * bucket.CostUSD / maximum, CornerRadius = new CornerRadius(2, 2, 0, 0), Background = costBrush });
            }
            cell.Children.Add(stack);
            var name = $"{BucketLabel(bucket, hourly)} · {(tokens ? $"{bucket.Tokens.Total:N0} Token" : Ui.Usd(bucket.CostUSD))}";
            ToolTipService.SetToolTip(cell, name);
            AutomationProperties.SetName(cell, name);
            cell.PointerEntered += (_, _) => { cell.Background = Ui.Brush(Ui.Fill(0.06)); select(bucket); };
            cell.PointerExited += (_, _) => { cell.Background = Ui.Brush(Colors.Transparent); select(null); };
            Grid.SetColumn(cell, slot);
            bars.Children.Add(cell);
        }
        chart.Children.Add(bars);
        Grid.SetColumn(axis, 1);
        chart.Children.Add(axis);

        var strip = new Canvas();
        var labels = ticks.Select(t => (t.Slot, Text: Ui.Text(t.Label, 9.5, secondary: true))).ToArray();
        foreach (var label in labels) strip.Children.Add(label.Text);
        strip.SizeChanged += (_, e) =>
        {
            double width = Math.Max(0, e.NewSize.Width - 2 * edge);
            foreach (var (slot, label) in labels)
            {
                label.Measure(new Windows.Foundation.Size(double.PositiveInfinity, 14));
                double left = edge + (slot + 0.5) * width / slots - label.DesiredSize.Width / 2;
                Canvas.SetLeft(label, Math.Clamp(left, 0, Math.Max(0, e.NewSize.Width - label.DesiredSize.Width)));
            }
        };
        Grid.SetRow(strip, 1);
        chart.Children.Add(strip);
        return chart;
    }

    public static Border Heatmap(IReadOnlyList<UsageBucket> days, DateTime? selected, Action<DateTime> onSelect)
    {
        var card = new StackPanel { Spacing = 8 };
        var title = new Grid();
        title.ColumnDefinitions.Add(new ColumnDefinition());
        title.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var span = Ui.Text("近 13 周", 10.5, secondary: true);
        Grid.SetColumn(span, 1);
        title.Children.Add(Ui.Text("活动热图", 12.5, FontWeights.SemiBold));
        title.Children.Add(span);
        card.Children.Add(title);
        card.Children.Add(Ui.CardDivider());

        var grid = new Grid { ColumnSpacing = 4, RowSpacing = 3 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(10) });
        for (int week = 0; week < 13; week++) grid.ColumnDefinitions.Add(new ColumnDefinition());
        for (int i = 0; i < 7; i++) grid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(12) });
        foreach (var (row, name) in new[] { (0, "一"), (2, "三"), (4, "五"), (6, "日") })
        {
            var weekday = Ui.Text(name, 9, secondary: true);
            Grid.SetRow(weekday, row);
            grid.Children.Add(weekday);
        }

        var focusDay = days.FirstOrDefault(day => day.Start.Date == selected);
        int active = days.Count(day => day.Tokens.Total > 0);
        string ActivityLabel(UsageBucket day) => $"{Ui.DayLabel(day.Key)} · {Ui.Tokens(day.Tokens.Total)} Token";
        string label = focusDay is not null ? ActivityLabel(focusDay) : active > 0 ? $"{active} 个活跃日" : "暂无活动";
        var detail = Ui.Text(label, 10, secondary: true, trim: true);
        var peak = Math.Max(1, days.Max(day => day.Tokens.Total));
        for (int i = 0; i < days.Count; i++)
        {
            var day = days[i];
            var count = day.Tokens.Total;
            int strength = Math.Min(HeatShades.Length - 1, (int)(Math.Sqrt((double)Math.Max(0, count) / peak) * HeatShades.Length));
            bool isSelected = day.Start.Date == selected;
            var fill = count > 0 ? Shade(HeatShades[strength]) : Ui.Fill(0.09);
            var patch = new Border { CornerRadius = new CornerRadius(2.5), Background = Ui.Brush(fill), BorderBrush = Ui.Brush(Ui.Fill(0.60)),
                                     BorderThickness = new Thickness(isSelected ? 1 : 0) };
            var button = Ui.Plain(patch, () => onSelect(day.Start.Date));
            button.MinWidth = 0;
            button.MinHeight = 0;
            button.VerticalContentAlignment = VerticalAlignment.Stretch;
            var name = $"{day.Key} · {count:N0} Token";
            ToolTipService.SetToolTip(button, $"{name} · 查看每小时用量");
            AutomationProperties.SetName(button, $"查看 {name} 的每小时用量");
            button.PointerEntered += (_, _) => { detail.Text = ActivityLabel(day); patch.BorderThickness = new Thickness(1); };
            button.PointerExited += (_, _) => { detail.Text = label; patch.BorderThickness = new Thickness(isSelected ? 1 : 0); };
            Grid.SetRow(button, i % 7);
            Grid.SetColumn(button, i / 7 + 1);
            grid.Children.Add(button);
        }
        card.Children.Add(grid);

        var footer = new Grid { Height = 14, ColumnSpacing = 4 };
        footer.ColumnDefinitions.Add(new ColumnDefinition());
        footer.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var scale = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 3 };
        scale.Children.Add(Ui.Text("少", 10, secondary: true));
        foreach (var shade in HeatShades)
            scale.Children.Add(new Border { Width = 8, Height = 8, CornerRadius = new CornerRadius(2), Background = Ui.Brush(Shade(shade)), IsHitTestVisible = false });
        scale.Children.Add(Ui.Text("多", 10, secondary: true));
        Grid.SetColumn(scale, 1);
        footer.Children.Add(detail);
        footer.Children.Add(scale);
        card.Children.Add(footer);
        return Ui.Card(card);
    }

    private static Color Shade(double level) => Color.FromArgb((byte)(255 * level), Ui.Coral.R, Ui.Coral.G, Ui.Coral.B);

    public static string BucketLabel(UsageBucket bucket, bool hourly) =>
        hourly ? bucket.Start.ToString("M/d HH:mm", CultureInfo.InvariantCulture) : Ui.DayLabel(bucket.Key);

    public static Border Pulse(string title, string value, string subtitle, string secondary)
    {
        var surface = new Grid();
        surface.Children.Add(ParticleField());
        var labels = new Grid { ColumnSpacing = 10, Padding = new Thickness(13, 8, 13, 8) };
        labels.ColumnDefinitions.Add(new ColumnDefinition());
        labels.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var subColor = Color.FromArgb(219, 238, 231, 248);
        var left = new StackPanel { Spacing = 4, VerticalAlignment = VerticalAlignment.Center };
        left.Children.Add(Ui.Text(title, 11.5, FontWeights.SemiBold, color: Colors.White, trim: true));
        left.Children.Add(Ui.Text(subtitle, 10.5, color: subColor, trim: true));
        var right = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        right.Children.Add(Ui.Text(value, 24, FontWeights.SemiBold, color: Colors.White, right: true));
        right.Children.Add(Ui.Text(secondary, 10, color: subColor, right: true));
        Grid.SetColumn(right, 1);
        labels.Children.Add(left);
        labels.Children.Add(right);
        surface.Children.Add(labels);

        return new Border
        {
            MinHeight = 66, CornerRadius = new CornerRadius(15), Child = surface,
            Background = Ui.Gradient(Color.FromArgb(255, 38, 20, 69), Color.FromArgb(255, 18, 15, 26)),
            BorderBrush = Ui.Brush(Color.FromArgb(62, 255, 255, 255)), BorderThickness = new Thickness(1),
        };
    }

    private static Canvas ParticleField()
    {
        var field = new Canvas
        {
            Width = 239, Height = 64, HorizontalAlignment = HorizontalAlignment.Left, IsHitTestVisible = false,
            Clip = new RectangleGeometry { Rect = new Windows.Foundation.Rect(0, 0, 239, 64) },
        };
        var animation = new Storyboard();
        for (int band = -1; band <= 1; band++)
        {
            var ribbon = new Polyline
            {
                Points = new PointCollection(),
                Stroke = Ui.Gradient(Color.FromArgb(176, 160, 96, 255), Color.FromArgb(0, 120, 55, 220)),
                StrokeThickness = band == 0 ? 6 : 3.5,
                StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round,
            };
            for (int step = 0; step <= 28; step++)
            {
                double t = step / 28.0;
                double y = 32 + 7 * band + 8 * Math.Sin(t * 8 + band * 0.4) + 3 * Math.Sin(t * 15);
                ribbon.Points.Add(new(-24 + t * 225, y));
            }
            var flow = new TranslateTransform();
            ribbon.RenderTransform = flow;
            AddFlow(animation, flow, "X", -9, 31, 1.7 + (band + 1) * 0.55);
            AddFlow(animation, flow, "Y", -3.5, 3.5, 1.5 + (band + 1) * 0.38);
            AddFlow(animation, ribbon, "Opacity", 0.35, 0.86, 2.0 + band * 0.45);
            field.Children.Add(ribbon);
        }
        var random = new Random(71);
        byte[] alpha = [70, 112, 168, 232];
        var layers = alpha.Select(_ => new GeometryGroup()).ToArray();
        for (int i = 0; i < 490; i++)
        {
            double x = random.NextDouble();
            double lane = 2 * random.NextDouble() - 1;
            double y = 32 + Math.Sin(x * 9) * 7 + lane * 21 * (1 - 0.55 * x);
            double radius = 0.30 + random.NextDouble() * 0.48;
            double intensity = (1 - x) * (1 - Math.Abs(lane) * 0.46) * random.NextDouble();
            int layer = Math.Min(alpha.Length - 1, (int)(Math.Sqrt(intensity) * alpha.Length));
            layers[layer].Children.Add(new EllipseGeometry { Center = new Windows.Foundation.Point(7 + x * 192, y), RadiusX = radius, RadiusY = radius });
        }
        for (int i = 0; i < layers.Length; i++)
        {
            var drift = new TranslateTransform();
            var dots = new Microsoft.UI.Xaml.Shapes.Path
            {
                Data = layers[i], Fill = Ui.Brush(Color.FromArgb(alpha[i], 198, 157, 255)), RenderTransform = drift,
            };
            field.Children.Add(dots);
            AddFlow(animation, drift, "X", -5, 6 + 4 * i, 1.6 + 0.4 * i);
            AddFlow(animation, drift, "Y", i % 2 == 0 ? -5 : 4, i % 2 == 0 ? 4 : -5, 1.8 + 0.3 * i);
            AddFlow(animation, dots, "Opacity", 0.54, 1, 1.8 + 0.6 * i);
        }
        if (new UISettings().AnimationsEnabled)
        {
            field.Loaded += (_, _) => animation.Begin();
            field.Unloaded += (_, _) => animation.Stop();
        }
        return field;
    }

    private static void AddFlow(Storyboard story, DependencyObject target, string property, double from, double to, double seconds)
    {
        var motion = new DoubleAnimation
        {
            From = from, To = to, Duration = TimeSpan.FromSeconds(seconds), AutoReverse = true,
            RepeatBehavior = RepeatBehavior.Forever,
            EasingFunction = new SineEase { EasingMode = EasingMode.EaseInOut },
        };
        Storyboard.SetTarget(motion, target);
        Storyboard.SetTargetProperty(motion, property);
        story.Children.Add(motion);
    }
}
