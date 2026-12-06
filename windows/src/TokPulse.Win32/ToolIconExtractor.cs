using System.Runtime.InteropServices;
using TokPulse.Core;

namespace TokPulse.Win32;

/// Extracts the official tool icon (Claude / Codex) from the app installed on this PC and caches it as a
/// PNG under %LOCALAPPDATA%\TOKPULSE\icons. Nothing is bundled or redistributed with TOKPULSE.
public static class ToolIconExtractor
{
    public static IEnumerable<string> ExeCandidates(ProviderFamily f)
    {
        var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        var pf = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        return f == ProviderFamily.Claude
            ? new[] { Path.Combine(local, "AnthropicClaude", "claude.exe"), Path.Combine(local, "Programs", "Claude", "Claude.exe"), Path.Combine(pf, "Claude", "Claude.exe") }
            : new[] { Path.Combine(local, "Programs", "Codex", "Codex.exe"), Path.Combine(pf, "Codex", "Codex.exe"), Path.Combine(local, "Programs", "ChatGPT", "ChatGPT.exe") };
    }

    /// Returns a cached PNG path, extracting it from the first installed executable if needed.
    public static string? CachedPng(ProviderFamily f, string cacheDir, int size = 64)
    {
        var target = Path.Combine(cacheDir, f == ProviderFamily.Claude ? "claude.png" : "codex.png");
        var exe = ExeCandidates(f).FirstOrDefault(File.Exists);
        if (File.Exists(target) && (exe is null || File.GetLastWriteTimeUtc(target) >= File.GetLastWriteTimeUtc(exe))) return target;
        if (exe is null || !OperatingSystem.IsWindows()) return File.Exists(target) ? target : null;
        try
        {
            var icons = new IntPtr[1]; var ids = new uint[1];
            if (PrivateExtractIcons(exe, 0, size, size, icons, ids, 1, 0) == 0 || icons[0] == IntPtr.Zero) return null;
            try
            {
                var bgra = IconToBgra(icons[0], size);
                if (bgra is null) return null;
                Directory.CreateDirectory(cacheDir);
                File.WriteAllBytes(target, PngStraight(bgra, size));
                return target;
            }
            finally { DestroyIcon(icons[0]); }
        }
        catch { return null; }
    }

    private static byte[]? IconToBgra(IntPtr hIcon, int size)
    {
        if (!GetIconInfo(hIcon, out var ii)) return null;
        try
        {
            var dc = GetDC(IntPtr.Zero);
            var bmi = new BITMAPINFOHEADER { biSize = Marshal.SizeOf<BITMAPINFOHEADER>(), biWidth = size, biHeight = -size, biPlanes = 1, biBitCount = 32 };
            var buf = new byte[size * size * 4];
            var ok = GetDIBits(dc, ii.hbmColor, 0, (uint)size, buf, ref bmi, 0);
            ReleaseDC(IntPtr.Zero, dc);
            if (ok == 0) return null;
            // Icons without an alpha channel: treat as opaque.
            bool hasAlpha = false;
            for (int i = 3; i < buf.Length; i += 4) if (buf[i] != 0) { hasAlpha = true; break; }
            if (!hasAlpha) for (int i = 3; i < buf.Length; i += 4) buf[i] = 255;
            return buf;
        }
        finally { DeleteObject(ii.hbmColor); DeleteObject(ii.hbmMask); }
    }

    /// PNG from straight-alpha BGRA (top row first).
    private static byte[] PngStraight(byte[] bgra, int n)
    {
        var pre = new byte[bgra.Length];   // PetRenderer.ToPng expects premultiplied input
        for (int i = 0; i < bgra.Length; i += 4)
        {
            double a = bgra[i + 3] / 255.0;
            pre[i] = (byte)(bgra[i] * a); pre[i + 1] = (byte)(bgra[i + 1] * a); pre[i + 2] = (byte)(bgra[i + 2] * a); pre[i + 3] = bgra[i + 3];
        }
        return PetRenderer.ToPng(pre, n);
    }

    [StructLayout(LayoutKind.Sequential)] private struct ICONINFO { public int fIcon; public int xHotspot, yHotspot; public IntPtr hbmMask, hbmColor; }
    [StructLayout(LayoutKind.Sequential)]
    private struct BITMAPINFOHEADER { public int biSize, biWidth, biHeight; public short biPlanes, biBitCount; public int biCompression, biSizeImage, biXPelsPerMeter, biYPelsPerMeter, biClrUsed, biClrImportant; }
    [DllImport("user32", CharSet = CharSet.Unicode)] private static extern uint PrivateExtractIcons(string file, int index, int cx, int cy, IntPtr[] icons, uint[] ids, uint count, uint flags);
    [DllImport("user32")] private static extern bool GetIconInfo(IntPtr hIcon, out ICONINFO info);
    [DllImport("user32")] private static extern bool DestroyIcon(IntPtr h);
    [DllImport("user32")] private static extern IntPtr GetDC(IntPtr h);
    [DllImport("user32")] private static extern int ReleaseDC(IntPtr h, IntPtr dc);
    [DllImport("gdi32")] private static extern int GetDIBits(IntPtr dc, IntPtr bmp, uint start, uint lines, byte[] bits, ref BITMAPINFOHEADER bmi, uint usage);
    [DllImport("gdi32")] private static extern bool DeleteObject(IntPtr obj);
}
