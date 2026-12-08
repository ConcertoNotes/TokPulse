using System.Runtime.InteropServices;
using Microsoft.UI.Dispatching;
using TokPulse.Core;

namespace TokPulse.App;

internal sealed class UpdateController
{
    private readonly Version _installed = typeof(App).Assembly.GetName().Version!;
    private readonly DispatcherQueueTimer _timer;
    private bool _checking;
    private bool _manualFeedback;
    private bool _stopped;
    private CancellationTokenSource? _installation;
    private UpdateProgressWindow? _progressWindow;
    public string InstalledVersion => _installed.ToString(3);

    public UpdateController(DispatcherQueue queue)
    {
        _timer = queue.CreateTimer();
        _timer.Interval = TimeSpan.FromSeconds(10);
        _timer.IsRepeating = false;
        _timer.Tick += async (_, _) =>
        {
            await CheckAsync(manual: false);
            if (_stopped) return;
            _timer.Interval = TimeSpan.FromHours(12);
            _timer.Start();
        };
    }

    public void Start()
    {
        if (Environment.GetCommandLineArgs().Contains("--update-failed"))
            Show("更新未完成", "已重新打开原版本，可以继续使用并稍后重试。更新日志保存在数据目录的 updates 文件夹。");
        _timer.Start();
    }

    public void Stop()
    {
        _stopped = true;
        _timer.Stop();
        _installation?.Cancel();
    }

    public async Task CheckAsync(bool manual)
    {
        _manualFeedback |= manual;
        if (_checking || _stopped) return;
        _checking = true;
        var installing = false;
        try
        {
            var architecture = RuntimeInformation.ProcessArchitecture.ToString().ToLowerInvariant();
            // The ZIP permits an atomic swap for installed and portable editions alike;
            // the updater retains uninstall files and existing local settings.
            var update = await GitHubUpdate.CheckAsync(_installed, architecture, portable: true);
            if (_stopped) return;
            if (update is null)
            {
                if (_manualFeedback) Show("已是最新版本", $"当前版本 {InstalledVersion}");
                return;
            }
            var app = App.Current;
            if (!_manualFeedback && app.Settings.LastOfferedUpdateVersion == update.Version) return;

            bool download = Confirm($"发现 TOKPULSE {update.Version}", $"当前版本 {InstalledVersion}。是否更新并重启？\n\n将自动下载并安装新版，完成后重新启动。设置和用量记录会保留。");
            app.Settings.LastOfferedUpdateVersion = update.Version;
            app.Settings.Save(app.Paths.SettingsFile);
            if (download)
            {
                installing = true;
                await InstallAsync(update);
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            if ((_manualFeedback || installing) && !_stopped)
            {
                var detail = error is InvalidOperationException ? error.Message : "请检查网络、GitHub 登录和安装目录权限后重试。";
                Show(installing ? "更新未完成" : "无法检查更新", $"{detail}\n\n当前版本可以继续使用。");
            }
        }
        finally { _checking = false; _manualFeedback = false; }
    }

    private async Task InstallAsync(GitHubUpdate update)
    {
        using var cancel = new CancellationTokenSource();
        _installation = cancel;
        _progressWindow = new UpdateProgressWindow(() => cancel.Cancel());
        _progressWindow.Activate();
        var progress = new Progress<UpdateProgress>(value => _progressWindow?.Report(value));
        WindowsUpdateInstaller.Plan? plan = null;
        try
        {
            plan = await WindowsUpdateInstaller.PrepareAsync(update, AppContext.BaseDirectory,
                Path.Combine(App.Current.Paths.AppData, "updates"), progress, cancel.Token);
            cancel.Token.ThrowIfCancellationRequested();
            _progressWindow.SetInstalling();
            await WindowsUpdateInstaller.StartHelperAsync(plan, AppContext.BaseDirectory, CancellationToken.None);
            _installation = null;
            _progressWindow.Finish();
            _progressWindow = null;
            App.Current.Quit();
        }
        catch
        {
            if (plan is not null) WindowsUpdateInstaller.Discard(plan);
            throw;
        }
        finally
        {
            _progressWindow?.Finish(); _progressWindow = null; _installation = null;
        }
    }

    private const uint Information = 0x40, Foreground = 0x10000, YesNo = 0x4, DefaultNo = 0x100;
    private static void Show(string title, string text) => MessageBox(IntPtr.Zero, text, title, Information | Foreground);
    private static bool Confirm(string title, string text) => MessageBox(IntPtr.Zero, text, title, Information | Foreground | YesNo | DefaultNo) == 6;

    // The app normally has no active WinUI window. A native dialog also works while the pet is hidden.
    [DllImport("user32.dll", EntryPoint = "MessageBoxW", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern int MessageBox(IntPtr owner, string text, string caption, uint flags);
}
