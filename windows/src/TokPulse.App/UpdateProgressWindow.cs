using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using TokPulse.Core;

namespace TokPulse.App;

internal sealed class UpdateProgressWindow : Window
{
    private readonly TextBlock _message = Ui.Text("正在准备更新…", 15, wrap: true);
    private readonly ProgressBar _bar = new() { IsIndeterminate = true, Minimum = 0, Maximum = 100 };
    private readonly TextBlock _detail = Ui.Text("设置和用量记录会保留", 12, secondary: true, wrap: true);
    private readonly Button _cancel = new() { Content = "取消", HorizontalAlignment = HorizontalAlignment.Right };
    private bool _finishing;

    public UpdateProgressWindow(Action cancel)
    {
        Title = "更新 TOKPULSE";
        var panel = new StackPanel { Spacing = 18, Padding = new Thickness(24) };
        panel.Background = Ui.Brush(Ui.Dark ? Windows.UI.Color.FromArgb(255, 32, 32, 32) : Windows.UI.Color.FromArgb(255, 249, 249, 249));
        panel.Children.Add(_message); panel.Children.Add(_bar); panel.Children.Add(_detail); panel.Children.Add(_cancel);
        _cancel.Click += (_, _) => { _cancel.IsEnabled = false; _message.Text = "正在取消…"; cancel(); };
        Content = panel;
        AppWindow.Resize(new Windows.Graphics.SizeInt32(460, 260));
        AppWindow.Closing += (_, args) =>
        {
            if (_finishing) return;
            args.Cancel = true;
            if (_cancel.IsEnabled) cancel();
        };
    }

    public void Report(UpdateProgress value)
    {
        _message.Text = value.Message;
        _bar.IsIndeterminate = value.Fraction is null;
        if (value.Fraction is { } fraction)
        {
            _bar.Value = fraction * 100;
            _detail.Text = $"{fraction:P0} · 下载完成后自动安装并重启";
        }
        else _detail.Text = "设置和用量记录会保留";
    }

    public void SetInstalling() { _cancel.IsEnabled = false; Report(new("安装包已就绪，正在重新启动…")); }
    public void Finish() { _finishing = true; Close(); }
}
