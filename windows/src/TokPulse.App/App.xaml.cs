using Microsoft.UI.Dispatching;
using Microsoft.Windows.AppNotifications;
using Microsoft.Windows.AppNotifications.Builder;
using Microsoft.UI.Xaml;
using Microsoft.Win32;
using System.Net.NetworkInformation;
using TokPulse.Core;
using TokPulse.Win32;

namespace TokPulse.App;

/// Single process: Win32 PetWindow (always visible, 48 DIP) + WinUI 3 HealthPanelWindow (created hidden,
/// content built only while visible) + tray icon used only to restore a hidden pet. No main window, no Dock/taskbar entry.
public partial class App : Application
{
    private static Mutex? _single;
    private DispatcherQueue _ui = null!;
    private EngineWorker _engine = null!;
    private TokPulsePaths _paths = null!;
    private PetWindow _pet = null!;
    private HealthPanelWindow _panel = null!;
    private SettingsWindow? _settings;
    private TrayIcon _tray = null!;
    public AppSettings Settings { get; private set; } = new();
    public MonitorSnapshot? Snapshot { get; private set; }
    public event Action<MonitorSnapshot>? SnapshotChanged;
    public static new App Current => (App)Application.Current;
    public EngineWorker Engine => _engine;
    public TokPulsePaths Paths => _paths;
    internal UpdateController Updates { get; private set; } = null!;
    private Dictionary<ProviderFamily, ClientQuotaReading> _clientQuotas = new();
    private HashSet<ProviderFamily> _checkingClientQuotas = new();
    internal event Action<ProviderFamily>? ClientQuotaChanged;

    public App()
    {
        UnhandledException += (_, e) =>
        {
            try
            {
                var directory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "TOKPULSE");
                Directory.CreateDirectory(directory);
                File.WriteAllText(Path.Combine(directory, "ui-error.log"), $"{DateTimeOffset.UtcNow:O}\n{e.Message}\n{e.Exception}");
            }
            catch { }
        };
        InitializeComponent();
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        _single = new Mutex(true, @"Local\TokPulse.SingleInstance", out var first);
        if (!first) { Exit(); return; }

        _ui = DispatcherQueue.GetForCurrentThread();
        _paths = TokPulsePaths.ForCurrentOS();
        _paths.EnsureDirectories();
        Settings = AppSettings.Load(_paths.SettingsFile);
        var helper = Path.Combine(AppContext.BaseDirectory, "tokpulse-statusline.exe");
        _engine = new EngineWorker(_paths, File.Exists(helper) ? helper : null, Settings);
        Snapshot = EngineWorker.LoadCached(_paths);          // panel can open instantly with the last known state
        _engine.SnapshotChanged += s => _ui.TryEnqueue(() => OnSnapshot(s));
        _engine.ClientQuotasChanged += (readings, checking) => RunOnUI(() => OnClientQuotas(readings, checking));
        _engine.Alerts += alerts => _ui.TryEnqueue(() => ShowAlerts(alerts));
        try { AppNotificationManager.Default.Register(); _notificationsReady = true; } catch { /* notifications unavailable: colour still changes */ }

        _panel = new HealthPanelWindow();                    // hidden; keeps the WinUI loop alive
        _pet = new PetWindow(Settings.PetSize, Settings.PetX, Settings.PetY) { HideInFullscreen = Settings.HideInFullscreen };
        _pet.Clicked += TogglePanel;
        _pet.Moved += (x, y) => { Settings.PetX = x; Settings.PetY = y; Settings.Save(_paths.SettingsFile); };
        _pet.MenuCommand += OnMenu;
        _pet.SetHealth(Snapshot?.Health ?? HealthLevel.Unknown);

        _tray = new TrayIcon();
        _tray.Activated += () => SetPetHidden(false);
        if (Settings.PetHidden) SetPetHidden(true);

        SystemEvents.PowerModeChanged += (_, e) =>
        {
            if (e.Mode == PowerModes.Suspend) _engine.Pause();
            else if (e.Mode == PowerModes.Resume) _engine.Resume();
        };
        NetworkChange.NetworkAvailabilityChanged += (_, e) => _engine.NetworkChanged(e.IsAvailable);
        _engine.NetworkChanged(NetworkInterface.GetIsNetworkAvailable());
        _engine.Start();
        Updates = new UpdateController(_ui);
        Updates.Start();
        var commandLine = Environment.GetCommandLineArgs();
        var readyIndex = Array.IndexOf(commandLine, "--update-ready");
        if (readyIndex >= 0 && readyIndex + 1 < commandLine.Length)
            try { File.WriteAllText(commandLine[readyIndex + 1], "ready"); } catch { }
    }

    private bool _notificationsReady;

    /// Low-quota toast notifications (Windows App SDK). Silently skipped if the OS disallows them.
    private void ShowAlerts(List<QuotaAlert> alerts)
    {
        if (!_notificationsReady) return;
        foreach (var a in alerts)
        {
            try
            {
                var n = new AppNotificationBuilder().AddText($"TOKPULSE · {a.Title}").AddText(a.Body).BuildNotification();
                n.Tag = a.Key.Length > 64 ? a.Key[^64..] : a.Key;
                AppNotificationManager.Default.Show(n);
            }
            catch { }
        }
    }

    private void OnSnapshot(MonitorSnapshot s)
    {
        Snapshot = s;
        _pet.SetHealth(s.Health);
        SnapshotChanged?.Invoke(s);
    }

    private void TogglePanel()
    {
        if (_panel.IsOpen) { _panel.HidePanel(); return; }
        if (_panel.ClosedRecently) return;    // the click that dismissed the panel must not reopen it
        _engine.PanelWillOpen();
        _panel.ShowNear(_pet.ScreenRect, _pet.Dpi);
    }

    private void OnMenu(string cmd)
    {
        switch (cmd)
        {
            case "refresh": ManualRefresh(); break;
            case "settings": OpenSettings(); break;
            case "update": _ = Updates.CheckAsync(manual: true); break;
            case "hide": SetPetHidden(true); break;
            case "quit": Quit(); break;
        }
    }

    public void SetPetHidden(bool hidden)
    {
        Settings.PetHidden = hidden; Settings.Save(_paths.SettingsFile);
        _pet.SetUserHidden(hidden);
        _tray.SetVisible(hidden);          // tray is only the recovery entry for a hidden pet
        if (hidden) _panel.HidePanel();
    }

    private DateTimeOffset _lastManual = DateTimeOffset.MinValue;
    public bool IsRefreshing { get; private set; }
    public event Action? RefreshStateChanged;

    /// Manual refresh, throttled to 30 s (the engine still honours back-off).
    public void ManualRefresh()
    {
        if (IsRefreshing) return;
        if (DateTimeOffset.UtcNow - _lastManual < TimeSpan.FromSeconds(30)) { _engine.ScheduleRecompute(); return; }
        _lastManual = DateTimeOffset.UtcNow;
        IsRefreshing = true; RefreshStateChanged?.Invoke();
        _engine.ManualRefresh(() => _ui.TryEnqueue(() => { IsRefreshing = false; RefreshStateChanged?.Invoke(); }));
    }

    internal ClientQuotaReading? ClientQuota(ProviderFamily family) => _clientQuotas.GetValueOrDefault(family);
    internal bool IsCheckingClientQuota(ProviderFamily family) => _checkingClientQuotas.Contains(family);

    private void OnClientQuotas(Dictionary<ProviderFamily, ClientQuotaReading> readings, HashSet<ProviderFamily> checking)
    {
        var changed = _clientQuotas.Keys.Concat(readings.Keys).Concat(_checkingClientQuotas).Concat(checking)
            .Distinct().Where(f => ClientQuota(f) != readings.GetValueOrDefault(f) ||
                                  IsCheckingClientQuota(f) != checking.Contains(f)).ToArray();
        _clientQuotas = readings;
        _checkingClientQuotas = checking;
        foreach (var family in changed) ClientQuotaChanged?.Invoke(family);
    }

    public void ApplySettings()
    {
        Settings.Save(_paths.SettingsFile);
        _engine.Settings = Settings;
        _pet.SetSize(Settings.PetSize);
        _pet.HideInFullscreen = Settings.HideInFullscreen;
        _engine.SettingsChanged();
    }

    public void OpenSettings()
    {
        // Let the panel's Click/native menu callback finish before dropping its visual tree
        // and creating another WinUI window on the same dispatcher.
        RunOnUI(() =>
        {
            _panel.HidePanel();
            if (_settings is null)
            {
                _settings = new SettingsWindow();
                _settings.Closed += (_, _) => _settings = null;
            }
            _settings.Activate();
        });
    }

    public void RunOnUI(Action a) => _ui.TryEnqueue(() => a());

    public void Quit()
    {
        Updates.Stop();
        if (_notificationsReady) try { AppNotificationManager.Default.Unregister(); } catch { }
        _tray.Dispose();
        _pet.Dispose();
        _engine.Dispose();
        _panel.Close();
        Exit();
    }
}
