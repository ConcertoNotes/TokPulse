using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using TokPulse.Core;

namespace TokPulse.App;

/// Minimal settings window (the only "real" window, opened on demand and destroyed on close).
public sealed class SettingsWindow : Window
{
    private readonly StackPanel _content = new() { Spacing = 14, Padding = new Thickness(24) };
    private readonly StackPanel _statusLineRows = new() { Spacing = 8 };
    private readonly TextBlock _message = Ui.Text("", 11, wrap: true);
    private bool _closed;

    public SettingsWindow()
    {
        Title = "TOKPULSE 设置";
        // Attach the root before resizing. Build the form only once this window has
        // its own live XamlRoot; the solid background also works without Mica.
        var root = new Grid
        {
            Background = Ui.Brush(Ui.Dark ? Windows.UI.Color.FromArgb(255, 32, 32, 32) : Windows.UI.Color.FromArgb(255, 249, 249, 249)),
        };
        root.Children.Add(new ScrollViewer
        {
            Content = _content,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        });
        _content.Children.Add(Ui.Text("正在加载设置…", 12, secondary: true));
        Content = root;
        root.Loaded += OnLoaded;
        Closed += (_, _) => _closed = true;
        AppWindow.Resize(new Windows.Graphics.SizeInt32(560, 760));
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "TokPulse.ico"));
    }

    private void OnLoaded(object sender, RoutedEventArgs e)
    {
        ((FrameworkElement)sender).Loaded -= OnLoaded;
        LoadSettings();
    }

    private void LoadSettings()
    {
        if (_closed) return;
        _content.Children.Clear();
        _statusLineRows.Children.Clear();
        _message.Text = "";
        try
        {
            BuildSettings();
            _content.UpdateLayout();
            App.Current.Engine.ConfigDirs(dirs => App.Current.RunOnUI(() =>
            {
                if (_closed) return;
                try { BuildStatusLineRows(dirs); }
                catch (Exception error)
                {
                    RecordError(error);
                    _statusLineRows.Children.Clear();
                    _statusLineRows.Children.Add(Ui.Text("无法读取状态栏集成配置，请关闭设置后重试。", 11, wrap: true));
                }
            }));
        }
        catch (Exception error)
        {
            RecordError(error);
            _content.Children.Clear();
            _content.Children.Add(Section("设置暂时无法加载"));
            _content.Children.Add(Ui.Text($"{error.GetType().Name}（0x{error.HResult:X8}）", 12, wrap: true));
            _content.Children.Add(Ui.Text("错误详情已保存到数据目录的 settings-error.log。可以重试，或将日志用于排查。", 12, secondary: true, wrap: true));
            var retry = new Button { Content = "重试" };
            retry.Click += (_, _) => App.Current.RunOnUI(LoadSettings);
            _content.Children.Add(retry);
            var data = new Button { Content = "打开数据目录" };
            data.Click += (_, _) => System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(App.Current.Paths.AppData) { UseShellExecute = true });
            _content.Children.Add(data);
        }
    }

    private static void RecordError(Exception error)
    {
        try
        {
            File.WriteAllText(Path.Combine(App.Current.Paths.AppData, "settings-error.log"),
                $"{DateTimeOffset.UtcNow:O}\nTOKPULSE {App.Current.Updates.InstalledVersion}\n{Environment.OSVersion}\n{error}");
        }
        catch { /* A diagnostic write must not prevent showing the recovery UI. */ }
    }

    private void BuildSettings()
    {
        var s = App.Current.Settings;
        var p = _content;

        p.Children.Add(Section("健康状态"));
        p.Children.Add(Toggle("使用最紧张的已知额度决定整体颜色", s.HealthUsesTightestWindow, v => s.HealthUsesTightestWindow = v));
        p.Children.Add(Number("琥珀色阈值（剩余 ≤ %）", s.WarningBelowPercent, 15, 60, v => s.WarningBelowPercent = v));
        p.Children.Add(Number("红色阈值（剩余 < %）", s.CriticalBelowPercent, 1, 25, v => s.CriticalBelowPercent = v));
        p.Children.Add(Ui.Text("外接 API 模式不会改变健康颜色；没有可靠额度数据时显示灰色。", 11, secondary: true, wrap: true));

        p.Children.Add(Section("刷新与通知"));
        var interval = new ComboBox { Header = "后台刷新频率", MinWidth = 200 };
        foreach (var m in AppSettings.RefreshChoices) interval.Items.Add(m == 0 ? "仅手动" : $"每 {m} 分钟");
        interval.SelectedIndex = Math.Max(0, Array.IndexOf(AppSettings.RefreshChoices, s.RefreshIntervalMinutes));
        interval.SelectionChanged += (_, _) => { s.RefreshIntervalMinutes = AppSettings.RefreshChoices[Math.Max(0, interval.SelectedIndex)]; App.Current.ApplySettings(); };
        p.Children.Add(interval);
        p.Children.Add(Toggle("额度变为琥珀色 / 红色时发送系统通知", s.LowQuotaNotifications, v => s.LowQuotaNotifications = v));
        p.Children.Add(Ui.Text("Claude Code 额度由状态栏实时推送，不需要轮询；后台刷新只影响 Codex 官方接口查询和本地文件检查。每个额度窗口每个周期最多提醒两次（琥珀、红色各一次）。", 11, secondary: true, wrap: true));

        p.Children.Add(Section("桌面宠物"));
        var slider = new Slider { Header = "图标大小（DIP）", Minimum = 40, Maximum = 64, StepFrequency = 2, Value = s.PetSize };
        slider.ValueChanged += (_, e) => { s.PetSize = e.NewValue; App.Current.ApplySettings(); };
        p.Children.Add(slider);
        p.Children.Add(Toggle("全屏应用运行时自动隐藏", s.HideInFullscreen, v => s.HideInFullscreen = v));
        var hide = new Button { Content = s.PetHidden ? "显示桌面宠物" : "隐藏桌面宠物（可从托盘恢复）" };
        hide.Click += (_, _) => { App.Current.SetPetHidden(!App.Current.Settings.PetHidden); hide.Content = App.Current.Settings.PetHidden ? "显示桌面宠物" : "隐藏桌面宠物（可从托盘恢复）"; };
        p.Children.Add(hide);

        p.Children.Add(Section("Claude Code 状态栏集成"));
        p.Children.Add(_statusLineRows);
        _statusLineRows.Children.Add(Ui.Text("正在读取集成状态…", 11, secondary: true));
        p.Children.Add(Ui.Text("默认开启：Claude Code 登录官方账号时，每次回复后状态栏都会推送 5 小时 / 每周额度和重置时间，TOKPULSE 只保存这几个字段。修改 settings.json 前会自动备份，原有状态栏命令会被完整保留并继续运行；关闭时原样恢复。", 11, secondary: true, wrap: true));

        p.Children.Add(Section("Codex"));
        p.Children.Add(Toggle("ChatGPT 登录时通过 codex app-server 按需读取额度", s.CodexLiveQuery, v => s.CodexLiveQuery = v));
        p.Children.Add(Ui.Text("仅在检测到 ChatGPT 登录时启动，最多每 5 分钟一次，失败后指数退避；API 模式下从不调用。", 11, secondary: true, wrap: true));

        p.Children.Add(Section("通用"));
        var version = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        version.Children.Add(Ui.Text($"当前版本 {App.Current.Updates.InstalledVersion}", 12, secondary: true));
        var check = new Button { Content = "检查更新…" };
        check.Click += async (_, _) =>
        {
            check.IsEnabled = false;
            check.Content = "正在检查…";
            try { await App.Current.Updates.CheckAsync(manual: true); }
            finally { check.IsEnabled = true; check.Content = "检查更新…"; }
        };
        version.Children.Add(check);
        p.Children.Add(version);
        var startup = new ToggleSwitch { Header = "登录 Windows 时启动", IsOn = Startup.IsEnabled };
        startup.Toggled += (_, _) => Startup.Set(startup.IsOn);
        p.Children.Add(startup);
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        var open = new Button { Content = "打开数据目录" };
        open.Click += (_, _) => System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(App.Current.Paths.AppData) { UseShellExecute = true });
        var quit = new Button { Content = "退出 TOKPULSE" };
        quit.Click += (_, _) => App.Current.Quit();
        row.Children.Add(open); row.Children.Add(quit);
        p.Children.Add(row);
        p.Children.Add(_message);
    }

    private static TextBlock Section(string t) { var x = Ui.Text(t, 14, FontWeights.SemiBold); x.Margin = new Thickness(0, 8, 0, 0); return x; }

    private static ToggleSwitch Toggle(string header, bool value, Action<bool> set)
    {
        var t = new ToggleSwitch { Header = header, IsOn = value };
        t.Toggled += (_, _) => { set(t.IsOn); App.Current.ApplySettings(); };
        return t;
    }

    private static NumberBox Number(string header, double value, double min, double max, Action<double> set)
    {
        var n = new NumberBox { Header = header, Value = value, Minimum = min, Maximum = max, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Inline, SmallChange = 1 };
        n.ValueChanged += (_, e) => { if (!double.IsNaN(e.NewValue)) { set(e.NewValue); App.Current.ApplySettings(); } };
        return n;
    }

    private void BuildStatusLineRows(List<string> dirs)
    {
        _statusLineRows.Children.Clear();
        var engine = App.Current.Engine;
        var helper = engine.HelperPath;
        if (helper is null) { _statusLineRows.Children.Add(Ui.Text("未找到 tokpulse-statusline.exe，无法启用。", 11, secondary: true)); return; }
        var inst = new StatusLineInstaller(App.Current.Paths, helper);
        foreach (var dir in dirs)
        {
            var state = inst.GetState(dir);
            var error = engine.StatusLineError(dir);
            var optedOut = (App.Current.Settings.StatusLineOptOut ?? new()).Any(d => TokPulsePaths.PathEq(d, dir));
            var g = new Grid();
            g.ColumnDefinitions.Add(new ColumnDefinition()); g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var info = new StackPanel();
            info.Children.Add(Ui.Text(dir, 12, FontWeights.Medium, trim: true));
            info.Children.Add(Ui.Text(error is not null ? $"无法自动启用：{error}" : state switch
            {
                StatusLineInstaller.State.InstalledChained => "已启用 · 原有状态栏照常运行",
                StatusLineInstaller.State.Installed => "已启用",
                StatusLineInstaller.State.Inconsistent => "已启用 · 串联记录缺失，重新打开开关可修复",
                StatusLineInstaller.State.Replaced => "状态栏命令已被其他程序替换，打开开关可重新启用",
                _ => optedOut ? "已关闭" : "未启用",
            }, 11, secondary: true, wrap: true));
            g.Children.Add(info);
            var on = state is StatusLineInstaller.State.Installed or StatusLineInstaller.State.InstalledChained or StatusLineInstaller.State.Inconsistent;
            var sw = new ToggleSwitch { IsOn = on, OnContent = "", OffContent = "", VerticalAlignment = VerticalAlignment.Center };
            sw.Toggled += (_, _) =>
            {
                if (sw.IsOn == on) return;
                try
                {
                    engine.SetStatusLine(sw.IsOn, dir);
                    App.Current.ApplySettings();
                    _message.Text = sw.IsOn ? $"已启用：{Path.Combine(dir, "settings.json")}（原文件已备份）" : "已关闭并恢复原状态栏配置";
                }
                catch (Exception ex) { _message.Text = ex.Message; }
                BuildStatusLineRows(dirs);
            };
            Grid.SetColumn(sw, 1); g.Children.Add(sw);
            _statusLineRows.Children.Add(g);
        }
    }
}

/// Per-user startup via HKCU\...\Run (unpackaged app; no admin rights needed).
internal static class Startup
{
    private const string Key = @"Software\Microsoft\Windows\CurrentVersion\Run";
    public static bool IsEnabled
    {
        get { using var k = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(Key); return k?.GetValue("TOKPULSE") is string; }
    }
    public static void Set(bool on)
    {
        using var k = Microsoft.Win32.Registry.CurrentUser.CreateSubKey(Key);
        if (on) k.SetValue("TOKPULSE", $"\"{Environment.ProcessPath}\"");
        else k.DeleteValue("TOKPULSE", false);
    }
}
