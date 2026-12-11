using System.Runtime.InteropServices;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Graphics;
using Windows.System;

namespace TokPulse.App;

/// Borderless, always-on-top tool window with Desktop Acrylic (system composition, no desktop screenshots)
/// plus a light top highlight. Hidden from taskbar and Alt+Tab. Opens next to the pet, picking the side with
/// room; closes on outside click (deactivation) and Esc. Its visual tree is dropped while hidden.
public sealed class HealthPanelWindow : Window
{
    public const double WidthDip = 320;   // compact: never covers much of the screen
    private readonly IntPtr _hwnd;
    private readonly Grid _host = new();
    private PanelContent? _content;
    private DateTime _closedAt = DateTime.MinValue;
    private (int X, int Y, int W, int H) _anchor;
    private uint _dpi = 96;

    public bool IsOpen { get; private set; }
    private bool _filePickerOpen;
    public bool ClosedRecently => (DateTime.UtcNow - _closedAt).TotalMilliseconds < 350;

    public HealthPanelWindow()
    {
        Title = "TOKPULSE";
        _hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
        SystemBackdrop = new DesktopAcrylicBackdrop();
        ExtendsContentIntoTitleBar = true;
        Content = _host;

        var presenter = OverlappedPresenter.CreateForToolWindow();
        presenter.SetBorderAndTitleBar(true, false);
        presenter.IsResizable = false;
        presenter.IsMaximizable = false;
        presenter.IsMinimizable = false;
        presenter.IsAlwaysOnTop = true;
        AppWindow.SetPresenter(presenter);
        AppWindow.IsShownInSwitchers = false;
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "TokPulse.ico"));
        int round = 2; // DWMWCP_ROUND
        DwmSetWindowAttribute(_hwnd, 33 /* DWMWA_WINDOW_CORNER_PREFERENCE */, ref round, sizeof(int));

        Activated += (_, e) =>
        {
            if (e.WindowActivationState == WindowActivationState.Deactivated && IsOpen && !_filePickerOpen) HidePanel();
        };
        _host.KeyDown += (_, e) => { if (e.Key == VirtualKey.Escape) { HidePanel(); e.Handled = true; } };
        AppWindow.Closing += (_, e) => { e.Cancel = true; HidePanel(); };   // Alt+F4 hides instead of exiting
    }

    internal async Task<string?> PickCursorCsv()
    {
        _filePickerOpen = true;
        try
        {
            var picker = new Microsoft.Windows.Storage.Pickers.FileOpenPicker(AppWindow.Id);
            picker.FileTypeFilter.Add(".csv");
            return (await picker.PickSingleFileAsync())?.Path;
        }
        finally { _filePickerOpen = false; }
    }

    public void ShowNear((int X, int Y, int Width, int Height) pet, uint dpi)
    {
        _anchor = (pet.X, pet.Y, pet.Width, pet.Height);
        _dpi = dpi;
        _content = new PanelContent(this);
        _host.Children.Add(_content.Root);
        IsOpen = true;
        Relayout();
        AppWindow.Show(true);            // the user clicked the pet: take focus so keyboard / Esc work
        _content.FocusFirst();
    }

    public void HidePanel()
    {
        if (!IsOpen) return;
        IsOpen = false;
        _closedAt = DateTime.UtcNow;
        AppWindow.Hide();
        _content?.Detach();
        _host.Children.Clear();          // release the whole visual tree (bars, lists) while hidden
        _content = null;
        App.Current.Engine.PanelDidClose();
    }

    /// Height follows content; position: beside the pet on the side with more room, clamped to the work area.
    public void Relayout()
    {
        if (_content is null) return;
        double scale = _dpi / 96.0;
        var area = DisplayArea.GetFromPoint(new PointInt32(_anchor.X + _anchor.W / 2, _anchor.Y + _anchor.H / 2), DisplayAreaFallback.Nearest).WorkArea;
        double maxDip = Math.Min(PanelContent.MaxHeightDip, area.Height / scale - 16);
        int w = (int)Math.Ceiling(WidthDip * scale);
        int h = (int)Math.Ceiling(_content.DesiredHeight(WidthDip, maxDip) * scale);
        int gap = (int)(8 * scale);
        int spaceLeft = _anchor.X - area.X, spaceRight = area.X + area.Width - (_anchor.X + _anchor.W);
        int x = spaceRight >= w + gap || spaceRight >= spaceLeft ? _anchor.X + _anchor.W + gap : _anchor.X - w - gap;
        int spaceBelow = area.Y + area.Height - _anchor.Y;
        int y = spaceBelow >= h ? _anchor.Y : _anchor.Y + _anchor.H - h;     // grow downward if possible, else upward
        x = Math.Clamp(x, area.X + gap, area.X + area.Width - w - gap);
        y = Math.Clamp(y, area.Y + gap, area.Y + area.Height - h - gap);
        AppWindow.MoveAndResize(new RectInt32(x, y, w, h));
    }

    [DllImport("dwmapi")] private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
}
