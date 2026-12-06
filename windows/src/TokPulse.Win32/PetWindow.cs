using System.Runtime.InteropServices;
using TokPulse.Core;
using static TokPulse.Win32.Native;

namespace TokPulse.Win32;

/// Transparent, borderless, always-on-top desktop pet.
/// - WS_EX_LAYERED + per-pixel alpha (UpdateLayeredWindow): fully transparent pixels do not receive the
///   mouse, so only the visible icon blocks the apps underneath.
/// - WS_EX_TOOLWINDOW: no taskbar button, not in Alt+Tab. WS_EX_NOACTIVATE + MA_NOACTIVATE: never steals focus.
/// - Click vs drag distinguished by the system drag threshold; edge snapping; position saved per monitor;
///   per-monitor DPI (WM_DPICHANGED); hides while a fullscreen app is in the foreground.
/// Must be created on a thread that pumps messages (the WinUI UI thread does).
public sealed class PetWindow : IDisposable
{
    public event Action? Clicked;
    public event Action<string>? MenuCommand;
    public event Action<int, int>? Moved;               // new top-left in physical px

    private const string ClassName = "TokPulse.PetWindow";
    private static WndProc? _procKeepAlive;
    private static readonly Dictionary<IntPtr, PetWindow> _windows = new();
    private readonly WinEventProc _foregroundProc;
    private IntPtr _hwnd, _hook;
    private double _sizeDip;
    private uint _dpi = 96;
    private HealthLevel _health = HealthLevel.Unknown;
    private PetRenderer.Rgb _dotFrom, _dotTo;
    private double _fade = 1, _press;
    private bool _down, _dragging, _hiddenForFullscreen, _userHidden;
    private POINT _downCursor, _downWindow;
    private const int TimerAnim = 1;
    private int _animFrame;

    public IntPtr Handle => _hwnd;
    public bool HideInFullscreen { get; set; } = true;

    public PetWindow(double sizeDip, double? x, double? y)
    {
        _sizeDip = Math.Clamp(sizeDip, 40, 64);
        _dotFrom = _dotTo = PetRenderer.HealthColor(HealthLevel.Unknown);
        _foregroundProc = OnForegroundChanged;
        var inst = GetModuleHandle(null);
        if (_procKeepAlive is null)
        {
            _procKeepAlive = StaticWndProc;
            var wc = new WNDCLASSEX
            {
                cbSize = Marshal.SizeOf<WNDCLASSEX>(), lpfnWndProc = Marshal.GetFunctionPointerForDelegate(_procKeepAlive),
                hInstance = inst, lpszClassName = ClassName, hCursor = LoadCursor(IntPtr.Zero, 32649 /* IDC_HAND */),
            };
            RegisterClassEx(ref wc);
        }
        _hwnd = CreateWindowEx(WS_EX_LAYERED | WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE, ClassName, "TOKPULSE",
                               WS_POPUP, 0, 0, 1, 1, IntPtr.Zero, IntPtr.Zero, inst, IntPtr.Zero);
        _windows[_hwnd] = this;
        _dpi = Math.Max(96, GetDpiForWindow(_hwnd));
        var start = ValidStart(x, y);
        Render(start.X, start.Y);
        ShowWindow(_hwnd, SW_SHOWNOACTIVATE);
        _hook = SetWinEventHook(EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_FOREGROUND, IntPtr.Zero, _foregroundProc, 0, 0, WINEVENT_OUTOFCONTEXT);
    }

    private int BodyPx => (int)Math.Round(_sizeDip * _dpi / 96.0);
    private int CanvasPx => PetRenderer.CanvasSize(BodyPx);

    /// Saved position if it is still on a connected monitor, otherwise bottom-right of the primary work area.
    private POINT ValidStart(double? x, double? y)
    {
        if (x is { } sx && y is { } sy)
        {
            var p = new POINT((int)sx, (int)sy);
            var mid = new POINT(p.X + CanvasPx / 2, p.Y + CanvasPx / 2);
            if (MonitorFromPoint(mid, MONITOR_DEFAULTTONULL) != IntPtr.Zero) return p;
        }
        var work = WorkArea(new POINT(0, 0));
        return new POINT(work.Right - CanvasPx - 24, work.Bottom - CanvasPx - 96);
    }

    private static RECT WorkArea(POINT p)
    {
        var mi = new MONITORINFO { cbSize = Marshal.SizeOf<MONITORINFO>() };
        GetMonitorInfo(MonitorFromPoint(p, MONITOR_DEFAULTTONEAREST), ref mi);
        return mi.rcWork;
    }

    internal RECT Bounds { get { GetWindowRect(_hwnd, out var r); return r; } }

    /// Physical-pixel bounds of the pet window (for placing the panel next to it).
    public (int X, int Y, int Width, int Height) ScreenRect { get { var r = Bounds; return (r.Left, r.Top, r.Width, r.Height); } }
    public uint Dpi => _dpi;

    public void SetHealth(HealthLevel h)
    {
        if (h == _health) return;
        _health = h;
        _dotFrom = PetRenderer.Mix(_dotFrom, _dotTo, _fade);
        _dotTo = PetRenderer.HealthColor(h);
        _fade = 0;
        StartAnimation();   // low-frequency 300 ms crossfade, then the timer stops
    }

    public void SetSize(double dip)
    {
        _sizeDip = Math.Clamp(dip, 40, 64);
        var r = Bounds; Render(r.Left, r.Top);
    }

    public void SetUserHidden(bool hidden)
    {
        _userHidden = hidden;
        ShowWindow(_hwnd, hidden || _hiddenForFullscreen ? SW_HIDE : SW_SHOWNOACTIVATE);
    }

    private void StartAnimation()
    {
        _animFrame = 0;
        SetTimer(_hwnd, (IntPtr)TimerAnim, 16, IntPtr.Zero);
    }

    private void Render(int x, int y)
    {
        var n = CanvasPx;
        var dot = PetRenderer.Mix(_dotFrom, _dotTo, _fade);
        var pixels = PetRenderer.Render(BodyPx, dot, _press);
        var screen = GetDC(IntPtr.Zero);
        var mem = CreateCompatibleDC(screen);
        var bmi = new BITMAPINFOHEADER { biSize = Marshal.SizeOf<BITMAPINFOHEADER>(), biWidth = n, biHeight = -n, biPlanes = 1, biBitCount = 32 };
        var dib = CreateDIBSection(screen, ref bmi, 0, out var bits, IntPtr.Zero, 0);
        Marshal.Copy(pixels, 0, bits, pixels.Length);
        var old = SelectObject(mem, dib);
        var pos = new POINT(x, y); var size = new SIZE(n, n); var src = new POINT(0, 0);
        var blend = new BLENDFUNCTION { BlendOp = AC_SRC_OVER, SourceConstantAlpha = 255, AlphaFormat = AC_SRC_ALPHA };
        UpdateLayeredWindow(_hwnd, screen, ref pos, ref size, mem, ref src, 0, ref blend, ULW_ALPHA);
        SelectObject(mem, old); DeleteObject(dib); DeleteDC(mem); ReleaseDC(IntPtr.Zero, screen);
    }

    // ── message handling ───────────────────────────────────────────────────

    private static IntPtr StaticWndProc(IntPtr h, uint msg, IntPtr w, IntPtr l) =>
        _windows.TryGetValue(h, out var me) ? me.WndProc(h, msg, w, l) : DefWindowProc(h, msg, w, l);

    private IntPtr WndProc(IntPtr h, uint msg, IntPtr w, IntPtr l)
    {
        switch (msg)
        {
            case WM_MOUSEACTIVATE:
                return (IntPtr)MA_NOACTIVATE;
            case WM_LBUTTONDOWN:
                _down = true; _dragging = false;
                GetCursorPos(out _downCursor);
                var r0 = Bounds; _downWindow = new POINT(r0.Left, r0.Top);
                SetCapture(h);
                return IntPtr.Zero;
            case WM_MOUSEMOVE:
                if (!_down) break;
                GetCursorPos(out var cur);
                int dx = cur.X - _downCursor.X, dy = cur.Y - _downCursor.Y;
                if (!_dragging && (Math.Abs(dx) > GetSystemMetrics(SM_CXDRAG) || Math.Abs(dy) > GetSystemMetrics(SM_CYDRAG))) _dragging = true;
                if (_dragging) SetWindowPos(h, HWND_TOPMOST, _downWindow.X + dx, _downWindow.Y + dy, 0, 0, SWP_NOSIZE | SWP_NOACTIVATE);
                return IntPtr.Zero;
            case WM_LBUTTONUP:
                if (!_down) break;
                _down = false;
                ReleaseCapture();
                if (_dragging) { SnapToEdge(); _dragging = false; }
                else { _press = 1; StartAnimation(); Clicked?.Invoke(); }   // click (not a drag) → toggle panel
                return IntPtr.Zero;
            case WM_CAPTURECHANGED:
                if (_down && _dragging) SnapToEdge();
                _down = false; _dragging = false;
                break;
            case WM_RBUTTONUP:
                ShowMenu();
                return IntPtr.Zero;
            case WM_TIMER when (long)w == TimerAnim:
                _animFrame++;
                var done = true;
                if (_fade < 1) { _fade = Math.Min(1, _fade + 16.0 / 300); done = false; }
                if (_press > 0) { _press = Math.Max(0, _press - 16.0 / 140); done = false; }
                var rb = Bounds; Render(rb.Left, rb.Top);
                if (done || _animFrame > 40) KillTimer(h, (IntPtr)TimerAnim);
                return IntPtr.Zero;
            case WM_DPICHANGED:
                _dpi = (uint)HiWord(w);
                var suggested = Marshal.PtrToStructure<RECT>(l);
                Render(suggested.Left, suggested.Top);
                return IntPtr.Zero;
            case WM_DISPLAYCHANGE:
                var rr = Bounds; var p = ValidStart(rr.Left, rr.Top); Render(p.X, p.Y);
                break;
        }
        return DefWindowProc(h, msg, w, l);
    }

    /// Snap to the nearest work-area edge when released within 24 DIP of it; always keep fully on screen.
    private void SnapToEdge()
    {
        var r = Bounds;
        var work = WorkArea(new POINT(r.Left + r.Width / 2, r.Top + r.Height / 2));
        int snap = (int)(24 * _dpi / 96.0), margin = (int)(4 * _dpi / 96.0);
        int x = Math.Clamp(r.Left, work.Left, work.Right - r.Width), y = Math.Clamp(r.Top, work.Top, work.Bottom - r.Height);
        if (x - work.Left < snap) x = work.Left + margin;
        else if (work.Right - (x + r.Width) < snap) x = work.Right - r.Width - margin;
        if (y - work.Top < snap) y = work.Top + margin;
        else if (work.Bottom - (y + r.Height) < snap) y = work.Bottom - r.Height - margin;
        SetWindowPos(_hwnd, HWND_TOPMOST, x, y, 0, 0, SWP_NOSIZE | SWP_NOACTIVATE);
        Moved?.Invoke(x, y);
    }

    private void ShowMenu()
    {
        var menu = CreatePopupMenu();
        AppendMenu(menu, MF_STRING, (UIntPtr)1, "立即刷新");
        AppendMenu(menu, MF_STRING, (UIntPtr)2, "设置…");
        AppendMenu(menu, MF_STRING, (UIntPtr)5, "检查更新…");
        AppendMenu(menu, MF_STRING, (UIntPtr)3, "隐藏宠物（可从托盘恢复）");
        AppendMenu(menu, MF_SEPARATOR, UIntPtr.Zero, null);
        AppendMenu(menu, MF_STRING, (UIntPtr)4, "退出 TOKPULSE");
        GetCursorPos(out var p);
        SetForegroundWindow(_hwnd);   // required for the menu to dismiss correctly
        var cmd = TrackPopupMenuEx(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, p.X, p.Y, _hwnd, IntPtr.Zero);
        DestroyMenu(menu);
        var name = cmd switch { 1 => "refresh", 2 => "settings", 3 => "hide", 4 => "quit", 5 => "update", _ => null };
        if (name is not null) MenuCommand?.Invoke(name);
    }

    /// Hide while a fullscreen app (game, video, presentation) owns the foreground on our monitor.
    private void OnForegroundChanged(IntPtr hook, uint evt, IntPtr hwnd, int idObject, int idChild, uint thread, uint time)
    {
        if (!HideInFullscreen) return;
        var fg = GetForegroundWindow();
        bool fullscreen = false;
        if (fg != IntPtr.Zero && fg != _hwnd && fg != GetShellWindow() && fg != GetDesktopWindow())
        {
            var cls = Native.ClassName(fg);
            if (cls is not ("Progman" or "WorkerW" or "Shell_TrayWnd") && GetWindowRect(fg, out var wr))
            {
                var mi = new MONITORINFO { cbSize = Marshal.SizeOf<MONITORINFO>() };
                GetMonitorInfo(MonitorFromWindow(fg, MONITOR_DEFAULTTONEAREST), ref mi);
                fullscreen = wr.Left <= mi.rcMonitor.Left && wr.Top <= mi.rcMonitor.Top && wr.Right >= mi.rcMonitor.Right && wr.Bottom >= mi.rcMonitor.Bottom;
            }
        }
        if (!fullscreen && SHQueryUserNotificationState(out var st) == 0) fullscreen = st is 3 /* BUSY */ or 4 /* D3D fullscreen */ or 6 /* presentation */;
        if (fullscreen == _hiddenForFullscreen) return;
        _hiddenForFullscreen = fullscreen;
        ShowWindow(_hwnd, fullscreen || _userHidden ? SW_HIDE : SW_SHOWNOACTIVATE);
    }

    public void Dispose()
    {
        if (_hook != IntPtr.Zero) UnhookWinEvent(_hook);
        if (_hwnd != IntPtr.Zero) { _windows.Remove(_hwnd); DestroyWindow(_hwnd); _hwnd = IntPtr.Zero; }
    }
}

/// Tray icon — only a fallback to restore the pet after the user hid it.
public sealed class TrayIcon : IDisposable
{
    private const uint CallbackMsg = WM_APP + 7;
    private static WndProc? _proc;
    private IntPtr _hwnd, _icon;
    private bool _added;
    public event Action? Activated;
    private static readonly Dictionary<IntPtr, TrayIcon> _map = new();

    public TrayIcon()
    {
        var inst = GetModuleHandle(null);
        if (_proc is null)
        {
            _proc = (h, m, w, l) =>
            {
                if (m == CallbackMsg && ((uint)(long)l == WM_LBUTTONUP || (uint)(long)l == WM_RBUTTONUP) && _map.TryGetValue(h, out var t)) t.Activated?.Invoke();
                return DefWindowProc(h, m, w, l);
            };
            var wc = new WNDCLASSEX { cbSize = Marshal.SizeOf<WNDCLASSEX>(), lpfnWndProc = Marshal.GetFunctionPointerForDelegate(_proc), hInstance = inst, lpszClassName = "TokPulse.Tray" };
            RegisterClassEx(ref wc);
        }
        _hwnd = CreateWindowEx(WS_EX_TOOLWINDOW, "TokPulse.Tray", "", 0, 0, 0, 0, 0, IntPtr.Zero, IntPtr.Zero, inst, IntPtr.Zero);
        _map[_hwnd] = this;
        _icon = MakeIcon(32);
    }

    public void SetVisible(bool visible)
    {
        var d = new NOTIFYICONDATA { cbSize = Marshal.SizeOf<NOTIFYICONDATA>(), hWnd = _hwnd, uID = 1, uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP,
                                     uCallbackMessage = CallbackMsg, hIcon = _icon, szTip = "TOKPULSE — 点击恢复桌面宠物", szInfo = "", szInfoTitle = "" };
        if (visible && !_added) _added = Shell_NotifyIcon(NIM_ADD, ref d);
        else if (!visible && _added) { Shell_NotifyIcon(NIM_DELETE, ref d); _added = false; }
    }

    private static IntPtr MakeIcon(int px)
    {
        var body = (int)(px / 1.3);
        var n = PetRenderer.CanvasSize(body);
        var pixels = PetRenderer.Render(body, PetRenderer.HealthColor(HealthLevel.Unknown));
        var screen = GetDC(IntPtr.Zero);
        var bmi = new BITMAPINFOHEADER { biSize = Marshal.SizeOf<BITMAPINFOHEADER>(), biWidth = n, biHeight = -n, biPlanes = 1, biBitCount = 32 };
        var color = CreateDIBSection(screen, ref bmi, 0, out var bits, IntPtr.Zero, 0);
        Marshal.Copy(pixels, 0, bits, pixels.Length);
        var mask = CreateBitmap(n, n, 1, 1, IntPtr.Zero);
        var ii = new ICONINFO { fIcon = 1, hbmColor = color, hbmMask = mask };
        var icon = CreateIconIndirect(ref ii);
        DeleteObject(color); DeleteObject(mask); ReleaseDC(IntPtr.Zero, screen);
        return icon;
    }

    public void Dispose()
    {
        SetVisible(false);
        if (_icon != IntPtr.Zero) DestroyIcon(_icon);
        if (_hwnd != IntPtr.Zero) { _map.Remove(_hwnd); DestroyWindow(_hwnd); }
    }
}
