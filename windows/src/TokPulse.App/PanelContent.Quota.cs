using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using TokPulse.Core;

namespace TokPulse.App;

public sealed partial class PanelContent
{
    private UIElement ClientQuotaCard(ProviderFamily family)
    {
        var reading = App.Current.ClientQuota(family);
        var checking = App.Current.IsCheckingClientQuota(family);
        var card = new StackPanel { Spacing = 9 };
        var header = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        header.Children.Add(ToolIcons.Icon(family, 24));
        header.Children.Add(Ui.Text(family.UsageName(), 13, FontWeights.SemiBold));
        if (checking) header.Children.Add(new ProgressRing { IsActive = true, Width = 16, Height = 16, MinWidth = 0, MinHeight = 0 });
        card.Children.Add(header);
        card.Children.Add(Ui.CardDivider());
        if (reading is { HasReading: true })
        {
            var now = DateTimeOffset.UtcNow;
            for (int i = 0; i < reading.Windows.Count; i++)
            {
                if (i > 0) card.Children.Add(Ui.CardDivider());
                card.Children.Add(QuotaBar(reading.Windows[i], now, cached: reading.Status != ClientQuotaStatus.Available));
            }
            for (int i = 0; i < reading.Counts.Count; i++)
            {
                if (reading.Windows.Count > 0 || i > 0) card.Children.Add(Ui.CardDivider());
                card.Children.Add(QuotaCountRow(reading.Counts[i], reading.ObservedAt, now, cached: reading.Status != ClientQuotaStatus.Available));
            }
            if (reading.Status == ClientQuotaStatus.Unavailable)
                card.Children.Add(Ui.Text("本次查询未成功，当前显示上次读数。", 10.5, secondary: true, wrap: true));
        }
        else
        {
            card.Children.Add(Ui.Text(QuotaMessage(family, reading?.Status, checking), 11.5, secondary: true, wrap: true));
        }
        if (QuotaHelp(family) is { } help)
            card.Children.Add(new HyperlinkButton { Content = help.Label + " ↗", NavigateUri = new Uri(help.Url),
                                                     Padding = new Thickness(0), FontSize = 11 });
        return Ui.Card(card);
    }

    private static UIElement QuotaCountRow(ClientQuotaCount count, DateTimeOffset? observed, DateTimeOffset now, bool cached)
    {
        var waiting = count.ResetsAt is { } reset && reset <= now;
        var stale = cached || now - observed > TimeSpan.FromMinutes(30);
        var row = new StackPanel { Spacing = 4 };
        var layout = new Grid { ColumnSpacing = 6 };
        layout.ColumnDefinitions.Add(new ColumnDefinition());
        layout.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        layout.Children.Add(Ui.Text(count.Label, 11.5, FontWeights.Medium, trim: true));
        var detail = waiting ? "等待更新" : count.Remaining is { } n ? $"剩余 {n:N0}" : "不限量";
        var value = Ui.Text(detail, 12, FontWeights.SemiBold, secondary: waiting || stale,
                            color: waiting || stale ? null : Ui.Health(count.Remaining == 0 ? HealthLevel.Critical : HealthLevel.Ok));
        Grid.SetColumn(value, 1); layout.Children.Add(value);
        row.Children.Add(layout);
        if (count.ResetsAt is { } at)
            row.Children.Add(Ui.Text(waiting ? "已到重置时间" : $"{Ui.Countdown(at, now)} · {Ui.Clock(at)}", 10, secondary: true));
        return row;
    }

    private static string QuotaMessage(ProviderFamily family, ClientQuotaStatus? status, bool checking)
    {
        if (!ClientQuotaQuery.IsSupported(family)) return family switch
        {
            ProviderFamily.Cursor => "在 Cursor 账户页查看套餐和额度。本机可导入 CSV 查看 Token 用量。",
            ProviderFamily.Dsh => "在 DeepSeek Harness 的账户页查看余额。本机会话记录可在「用量」查看。",
            ProviderFamily.OpenCode => "OpenCode Go 的订阅额度可在官方工作区查看。其他模型的额度由各提供商管理。",
            ProviderFamily.Devin => "在 Devin 账户的账单页查看 ACU 用量和剩余额度。",
            _ => "可在「用量」查看本机会话记录。",
        };
        if (!App.Current.Engine.Online) return "网络离线，恢复连接后可刷新额度。";
        if (checking) return "正在通过官方客户端读取额度…";
        return status switch
        {
            ClientQuotaStatus.ClientMissing => $"未找到 {family.UsageName()} 的命令行客户端。安装并登录后，点右上角刷新。",
            ClientQuotaStatus.RuntimeMissing => "找不到 Node.js。安装 Node.js 22 或更新版本后，点右上角刷新。",
            ClientQuotaStatus.SignInRequired => $"请在 {family.UsageName()} 中登录官方账号，再点右上角刷新。",
            ClientQuotaStatus.ApiMode => "当前使用 API 或云项目认证。请在服务商的控制台查看此账户的额度。",
            ClientQuotaStatus.UnsupportedVersion => "当前客户端版本未提供可读取的额度。更新官方客户端后再试。",
            ClientQuotaStatus.NoQuota => "官方客户端未返回可显示的额度窗口。",
            ClientQuotaStatus.Unavailable => "暂时无法读取额度。可在官方客户端确认登录状态，再点刷新。",
            _ => App.Current.Settings.RefreshIntervalMinutes > 0 ? "等待后台同步额度…" : "点右上角刷新，读取当前额度。",
        };
    }

    private static (string Label, string Url)? QuotaHelp(ProviderFamily family) => family switch
    {
        ProviderFamily.Kimi => ("Kimi 用量", "https://www.kimi.com/code/console"),
        ProviderFamily.Gemini => ("Gemini 额度说明", "https://geminicli.com/docs/resources/quota-and-pricing/"),
        ProviderFamily.Copilot => ("Copilot 用量", "https://github.com/settings/copilot"),
        ProviderFamily.Antigravity => ("Antigravity 额度说明", "https://antigravity.google/docs/cli/commands/usage/"),
        ProviderFamily.Cursor => ("Cursor 用量", "https://cursor.com/dashboard?tab=usage"),
        ProviderFamily.Dsh => ("DeepSeek Harness 官网", "https://www.deepseek.com/harness"),
        ProviderFamily.OpenCode => ("OpenCode Go 用量", "https://opencode.ai/docs/go/#usage"),
        ProviderFamily.Devin => ("Devin 用量", "https://app.devin.ai/settings/billing"),
        _ => null,
    };

    private static (HealthLevel Level, string Text) ClientQuotaFooter(ProviderFamily family)
    {
        var now = DateTimeOffset.UtcNow;
        if (App.Current.IsCheckingClientQuota(family)) return (HealthLevel.Unknown, "正在读取额度");
        if (ClientQuotaQuery.IsSupported(family) && !App.Current.Engine.Online) return (HealthLevel.Warning, "离线 · 暂停额度查询");
        if (App.Current.ClientQuota(family) is not { HasReading: true } reading) return (HealthLevel.Unknown, $"额度 · {family.UsageName()}");
        if (reading.IsAwaitingUpdate(now)) return (HealthLevel.Warning, "额度已到重置时间");
        var age = Ui.Relative(reading.ObservedAt);
        if (reading.IsStale(now)) return (HealthLevel.Warning, $"额度 · {age}读数");
        return (reading.Status == ClientQuotaStatus.Available ? HealthLevel.Ok : HealthLevel.Warning, $"额度 · {age}更新");
    }
}
