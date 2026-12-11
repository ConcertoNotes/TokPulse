using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using TokPulse.Core;
using Windows.UI;
using Windows.UI.Text;

namespace TokPulse.App;

/// Small styling helpers shared by the panel and settings window (same tokens as macOS Theme.swift).
internal static class Ui
{
    public static bool Dark => Application.Current.RequestedTheme == ApplicationTheme.Dark;

    /// Health colours from the logo perch (green / amber / coral-red) — same as macOS Theme.swift.
    public static Color Health(HealthLevel h) => h switch
    {
        HealthLevel.Ok => Color.FromArgb(255, 79, 158, 110),
        HealthLevel.Warning => Color.FromArgb(255, 240, 168, 59),
        HealthLevel.Critical => Color.FromArgb(255, 224, 84, 59),
        _ => Color.FromArgb(255, 153, 158, 168),
    };
    public static Color HealthText(HealthLevel h) => h switch
    {
        HealthLevel.Warning => Color.FromArgb(255, 163, 102, 20),
        HealthLevel.Critical => Color.FromArgb(255, 179, 51, 33),
        HealthLevel.Ok => Color.FromArgb(255, 46, 115, 74),
        _ => Color.FromArgb(255, 60, 60, 60),
    };

    public static readonly Color Coral = Color.FromArgb(255, 222, 118, 88);       // #DE7658
    public static readonly Color CoralDeep = Color.FromArgb(255, 201, 95, 66);    // #C95F42

    /// Neutral overlay that works on both acrylic themes.
    public static Color Fill(double a) => Dark ? Color.FromArgb((byte)(a * 255), 255, 255, 255) : Color.FromArgb((byte)(a * 255), 0, 0, 0);
    public static Color Surface(double a) => Dark ? Color.FromArgb((byte)(a * 70), 255, 255, 255) : Color.FromArgb((byte)(a * 255), 255, 255, 255);

    public static SolidColorBrush Brush(Color c) => new(c);
    public static LinearGradientBrush Gradient(Color a, Color b, bool vertical = false)
    {
        var g = new LinearGradientBrush { StartPoint = new(0, 0), EndPoint = vertical ? new(0, 1) : new(1, 1) };
        g.GradientStops.Add(new GradientStop { Color = a, Offset = 0 });
        g.GradientStops.Add(new GradientStop { Color = b, Offset = 1 });
        return g;
    }
    public static LinearGradientBrush BrandBrush() => Gradient(Color.FromArgb(255, 232, 135, 102), Coral, vertical: true);
    public static SolidColorBrush CoralBrush() => new(Coral);

    public static TextBlock Text(string s, double size, FontWeight? weight = null, bool secondary = false, Color? color = null,
                                 bool trim = false, bool wrap = false, bool center = false, bool right = false, bool valign = false)
    {
        var t = new TextBlock
        {
            Text = s, FontSize = size, FontWeight = weight ?? FontWeights.Normal,
            TextTrimming = trim ? TextTrimming.CharacterEllipsis : TextTrimming.None,
            TextWrapping = wrap ? TextWrapping.WrapWholeWords : TextWrapping.NoWrap,
            TextAlignment = center ? TextAlignment.Center : right ? TextAlignment.Right : TextAlignment.Left,
            HorizontalAlignment = center ? HorizontalAlignment.Center : right ? HorizontalAlignment.Right : HorizontalAlignment.Stretch,
            VerticalAlignment = valign ? VerticalAlignment.Bottom : VerticalAlignment.Center,
        };
        if (color is { } c) t.Foreground = Brush(c);
        else if (secondary) t.Opacity = 0.62;
        return t;
    }

    /// White frosted card with a light outline and optional warm tint.
    public static Border Card(UIElement child, double padding = 12, Color? tint = null) => new()
    {
        Child = child, Padding = new Thickness(padding), CornerRadius = new CornerRadius(14),
        Background = tint is { } t
            ? Gradient(Color.FromArgb((byte)(Dark ? 56 : 52), t.R, t.G, t.B), Dark ? Color.FromArgb(16, 255, 255, 255) : Color.FromArgb(140, 255, 255, 255))
            : Brush(Dark ? Color.FromArgb(26, 255, 255, 255) : Color.FromArgb(184, 255, 255, 255)),
        BorderThickness = new Thickness(1),
        BorderBrush = Brush(Fill(Dark ? 0.18 : 0.13)),
    };

    public static Rectangle CardDivider() => new() { Height = 1, Fill = Brush(Fill(0.11)) };

    public static Border StatTile(string title, string value, double valueSize = 13)
    {
        var content = new StackPanel { Spacing = 2 };
        content.Children.Add(Text(title, 10, secondary: true));
        content.Children.Add(Text(value, valueSize, FontWeights.SemiBold, trim: true));
        return new Border
        {
            Child = content, CornerRadius = new CornerRadius(9), Padding = new Thickness(8, 6, 8, 6),
            Background = Brush(Surface(0.78)), BorderThickness = new Thickness(1), BorderBrush = Brush(Fill(0.14)),
        };
    }

    public static Ellipse Dot(Color c, double size) => new() { Width = size, Height = size, Fill = Brush(c), VerticalAlignment = VerticalAlignment.Center };

    public static Grid Bar(double fraction, Color? color, double height)
    {
        fraction = Math.Clamp(fraction, 0, 1);
        var g = new Grid { Height = height };
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(Math.Max(fraction, 0.0001), GridUnitType.Star) });
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(Math.Max(1 - fraction, 0.0001), GridUnitType.Star) });
        var track = new Border { CornerRadius = new CornerRadius(height / 2), Background = Brush(Fill(0.08)) };
        Grid.SetColumnSpan(track, 2); g.Children.Add(track);
        if (fraction > 0)
            g.Children.Add(new Border { CornerRadius = new CornerRadius(height / 2), Background = color is { } c ? Gradient(Color.FromArgb(190, c.R, c.G, c.B), c) : BrandBrush() });
        return g;
    }

    public static UIElement Ring(double? rate)
    {
        var g = new Grid { Width = 66, Height = 66 };
        g.Children.Add(new Ellipse { Stroke = Brush(Fill(0.08)), StrokeThickness = 6 });
        if (rate is { } r && r > 0)
        {
            // Arc from 12 o'clock, clockwise.
            double a = Math.Min(r, 0.9999) * 2 * Math.PI, rad = 30;
            var end = new Windows.Foundation.Point(33 + rad * Math.Sin(a), 33 - rad * Math.Cos(a));
            var fig = new PathFigure { StartPoint = new(33, 3) };
            fig.Segments.Add(new ArcSegment { Point = end, Size = new(rad, rad), IsLargeArc = a > Math.PI, SweepDirection = SweepDirection.Clockwise });
            var geo = new PathGeometry(); geo.Figures.Add(fig);
            g.Children.Add(new Microsoft.UI.Xaml.Shapes.Path { Data = geo, Stroke = BrandBrush(), StrokeThickness = 6, StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round });
        }
        var t = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        t.Children.Add(Text(rate is { } x ? $"{x * 100:0}%" : "—", 13, FontWeights.Bold, center: true));
        t.Children.Add(Text("缓存命中", 8.5, secondary: true, center: true));
        g.Children.Add(t);
        return g;
    }

    /// Product logo (public/logo.png) on a white rounded tile.
    public static UIElement LogoTile(double size)
    {
        var img = new Image { Margin = new Thickness(size * 0.1), Stretch = Stretch.Uniform,
                              Source = new Microsoft.UI.Xaml.Media.Imaging.BitmapImage(new Uri(System.IO.Path.Combine(AppContext.BaseDirectory, "Assets", "logo-mark.png"))) };
        return new Border { Width = size, Height = size, CornerRadius = new CornerRadius(size * 0.28), Child = img,
                            Background = Brush(Dark ? Color.FromArgb(40, 255, 255, 255) : Color.FromArgb(235, 255, 255, 255)) };
    }

    public static UIElement BrandMark(double size)
    {
        var g = new Grid { Width = size, Height = size };
        g.Children.Add(new Border { CornerRadius = new CornerRadius(size * 0.32), Background = BrandBrush(),
                                    BorderThickness = new Thickness(0.6), BorderBrush = Brush(Color.FromArgb(90, 255, 255, 255)) });
        var pts = new PointCollection();
        foreach (var (x, y) in new[] { (0.18, 0.5), (0.40, 0.5), (0.48, 0.30), (0.58, 0.72), (0.66, 0.5), (0.82, 0.5) }) pts.Add(new(x * size, y * size));
        g.Children.Add(new Polyline { Points = pts, Stroke = Brush(Colors.White), StrokeThickness = size * 0.085, StrokeLineJoin = PenLineJoin.Round,
                                      StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round });
        return g;
    }

    public static Button IconButton(string glyph, string tip, Action onClick)
    {
        var b = new Button
        {
            Content = new FontIcon { Glyph = glyph, FontSize = 12 }, Width = 28, Height = 28, Padding = new Thickness(0),
            CornerRadius = new CornerRadius(14), Background = Brush(Fill(0.07)), BorderThickness = new Thickness(0),
        };
        ToolTipService.SetToolTip(b, tip);
        AutomationProperties.SetName(b, tip);
        b.Click += (_, _) => onClick();
        return b;
    }

    public static Button Plain(UIElement content, Action onClick)
    {
        var b = new Button { Content = content, Background = new SolidColorBrush(Colors.Transparent), BorderThickness = new Thickness(0),
                             Padding = new Thickness(0), HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch };
        b.Click += (_, _) => onClick();
        return b;
    }

    public static UIElement Note(string glyph, string text)
    {
        var g = new Grid { ColumnSpacing = 6 };
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); g.ColumnDefinitions.Add(new ColumnDefinition());
        g.Children.Add(new FontIcon { Glyph = glyph, FontSize = 10, Opacity = 0.7, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 2, 0, 0) });
        var t = Text(text, 10.5, secondary: true, wrap: true); Grid.SetColumn(t, 1); g.Children.Add(t);
        return g;
    }

    public static HyperlinkButton UsageLink(ProviderFamily f, bool compact = false)
    {
        var link = new HyperlinkButton
        {
            Content = compact ? "官方用量 ↗" : "打开官方用量页面 ↗", FontSize = compact ? 10 : 11, Padding = new Thickness(0),
            NavigateUri = new Uri(f == ProviderFamily.Claude ? "https://claude.ai/settings/usage" : "https://chatgpt.com/codex/settings/usage"),
        };
        return link;
    }

    public static string Tokens(long v) => v switch
    {
        >= 1_000_000_000 => $"{v / 1e9:0.00}B",
        >= 1_000_000 => $"{v / 1e6:0.0}M",
        >= 1_000 => $"{v / 1e3:0.0}K",
        _ => v.ToString(),
    };
    public static string Usd(double v) => $"${v:0.00}";
    public static string TokensPrecise(long v) => v >= 1_000_000 ? $"{v / 1e6:0.00}M" : v >= 1_000 ? $"{v / 1e3:0.0}K" : v.ToString();
    private static readonly string[] Weekdays = { "周日", "周一", "周二", "周三", "周四", "周五", "周六" };
    /// "2026-11-30" → "11/30 周一"
    public static string DayLabel(string day) =>
        DateTime.TryParseExact(day, "yyyy-MM-dd", System.Globalization.CultureInfo.InvariantCulture, System.Globalization.DateTimeStyles.None, out var d)
            ? $"{d.Month}/{d.Day} {Weekdays[(int)d.DayOfWeek]}" : day;
    public static string MonthTitle(string month) => $"{month[..4]}年{int.Parse(month[5..])}月";
    public static string Today() => $"{DateTime.Now.Month}月{DateTime.Now.Day}日";

    public static string Relative(DateTimeOffset? d)
    {
        if (d is null) return "从未";
        var s = (DateTimeOffset.UtcNow - d.Value).TotalSeconds;
        return s < 60 ? "刚刚" : s < 3600 ? $"{(int)(s / 60)} 分钟前" : s < 86400 ? $"{(int)(s / 3600)} 小时前" : $"{(int)(s / 86400)} 天前";
    }

    public static string QuotaPercent(double value)
        => value > 0 && value < 0.1 ? "<0.1%" : value > 99.9 && value < 100 ? ">99.9%" : $"{value:0.#}%";

    public static string Countdown(DateTimeOffset to, DateTimeOffset now)
    {
        var s = (int)(to - now).TotalSeconds;
        if (s <= 0) return "已到重置时间";
        int d = s / 86400, h = s % 86400 / 3600, m = s % 3600 / 60;
        return d > 0 ? $"{d} 天 {h} 小时后重置" : h > 0 ? $"{h} 小时 {m} 分后重置" : $"{Math.Max(1, m)} 分钟后重置";
    }

    public static string Clock(DateTimeOffset d)
    {
        var l = d.ToLocalTime();
        return l.Date == DateTime.Now.Date ? l.ToString("HH:mm") : l.ToString("M月d日 HH:mm");
    }

    /// Header copy by time of day (same as macOS Fmt.greeting).
    public static (string Title, string Subtitle) Greeting() => DateTime.Now.Hour switch
    {
        >= 5 and < 9 => ("早上好，开工啦", "新的一天，新的灵感"),
        >= 9 and < 12 => ("今天也在创造未来", "每一枚 Token 都有价值"),
        >= 12 and < 14 => ("午间小憩一下", "补充能量再出发"),
        >= 14 and < 18 => ("下午好，保持专注", "每一枚 Token 都有价值"),
        >= 18 and < 23 => ("晚上好，辛苦啦", "火力全开！"),
        _ => ("夜深啦，早点睡", "火力全开！"),
    };
}
