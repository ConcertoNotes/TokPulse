using System.Diagnostics;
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

    public void Start() => _timer.Start();

    public void Stop()
    {
        _stopped = true;
        _timer.Stop();
    }

    public async Task CheckAsync(bool manual)
    {
        _manualFeedback |= manual;
        if (_checking || _stopped) return;
        _checking = true;
        try
        {
            var architecture = RuntimeInformation.ProcessArchitecture.ToString().ToLowerInvariant();
            bool portable = !Directory.EnumerateFiles(AppContext.BaseDirectory, "unins*.exe").Any();
            var update = await GitHubUpdate.CheckAsync(_installed, architecture, portable);
            if (_stopped) return;
            if (update is null)
            {
                if (_manualFeedback) Show("已是最新版本", $"当前版本 {InstalledVersion}");
                return;
            }
            var app = App.Current;
            if (!_manualFeedback && app.Settings.LastOfferedUpdateVersion == update.Version) return;

            var package = portable ? "Windows 便携版" : "Windows 安装包";
            bool download = Confirm($"发现 TOKPULSE {update.Version}", $"当前版本 {InstalledVersion}。要打开 GitHub 下载新的{package}吗？");
            app.Settings.LastOfferedUpdateVersion = update.Version;
            app.Settings.Save(app.Paths.SettingsFile);
            if (download) OpenDownload(update.DownloadUri);
        }
        catch (Exception error)
        {
            if (_manualFeedback && !_stopped)
            {
                var detail = error is InvalidOperationException ? error.Message : "暂时无法读取 GitHub Releases，请稍后重试。";
                if (Confirm("无法检查更新", $"{detail}\n\n要打开 GitHub Releases 吗？")) OpenDownload(GitHubUpdate.ReleasesPage);
            }
        }
        finally { _checking = false; _manualFeedback = false; }
    }

    private static void OpenDownload(Uri uri)
    {
        try { Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true })?.Dispose(); }
        catch { Show("无法打开下载链接", $"可以在 GitHub Releases 下载更新。\n\n{GitHubUpdate.ReleasesPage}"); }
    }

    private const uint Information = 0x40, Foreground = 0x10000, YesNo = 0x4, DefaultNo = 0x100;
    private static void Show(string title, string text) => MessageBox(IntPtr.Zero, text, title, Information | Foreground);
    private static bool Confirm(string title, string text) => MessageBox(IntPtr.Zero, text, title, Information | Foreground | YesNo | DefaultNo) == 6;

    // The app normally has no active WinUI window. A native dialog also works while the pet is hidden.
    [DllImport("user32.dll", EntryPoint = "MessageBoxW", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern int MessageBox(IntPtr owner, string text, string caption, uint flags);
}
