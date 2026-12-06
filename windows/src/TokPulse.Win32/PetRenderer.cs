using System.IO.Compression;
using TokPulse.Core;

namespace TokPulse.Win32;

/// Renders the desktop pet: the product logo (public/logo.png) on a white rounded tile with a soft shadow and a
/// health dot, into a premultiplied BGRA buffer. Pure C# (no GDI+/Direct2D/WebView); a 48 DIP pet at 150 % is
/// ~94×94 px and is rendered only when something changes (state, DPI, click feedback) — never on a timer loop.
public static class PetRenderer
{
    public readonly record struct Rgb(double R, double G, double B);

    /// Same health colours as macOS (taken from the logo perch: green / amber / coral-red).
    public static Rgb HealthColor(HealthLevel h) => h switch
    {
        HealthLevel.Ok => new(0.31, 0.62, 0.43),
        HealthLevel.Warning => new(0.94, 0.66, 0.23),
        HealthLevel.Critical => new(0.88, 0.33, 0.23),
        _ => new(0.60, 0.62, 0.66),
    };

    private const int LogoSize = 256;
    private static readonly Lazy<byte[]> _logo = new(() =>
    {
        using var s = typeof(PetRenderer).Assembly.GetManifestResourceStream("logo-mark-256.rgba");
        if (s is null) return new byte[LogoSize * LogoSize * 4];
        var b = new byte[LogoSize * LogoSize * 4];
        s.ReadExactly(b);
        return b;
    });

    /// Canvas is larger than the tile so the soft shadow fits; transparent pixels are click-through.
    public static int CanvasSize(int bodyPx) => (int)Math.Ceiling(bodyPx * 1.3);

    /// <param name="press">0..1 click feedback (slight squash)</param>
    /// <param name="dot">health dot colour (already cross-faded by the caller)</param>
    public static byte[] Render(int bodyPx, Rgb dot, double press = 0, bool blink = false)
    {
        int n = CanvasSize(bodyPx);
        var buf = new byte[n * n * 4];
        double s = bodyPx * (1 - 0.06 * press);
        double cx = n / 2.0, cy = n / 2.0 - bodyPx * 0.04 + bodyPx * 0.02 * press;
        double half = s / 2, radius = s * 0.28;
        // Logo square inside the tile (8 % padding).
        double lx0 = cx - half + s * 0.08, ly0 = cy - half + s * 0.08, ls = s * 0.84;
        var logo = _logo.Value;
        const int ss = 3;   // 3×3 supersampling of the 256 px logo

        for (int y = 0; y < n; y++)
        for (int x = 0; x < n; x++)
        {
            double px = x + 0.5, py = y + 0.5;
            // 1. soft shadow
            double ds = RoundRect(px - cx, py - (cy + s * 0.06), half * 0.96, half * 0.96, radius);
            double shadowA = 0.22 * Math.Clamp(1 - (ds + s * 0.02) / (s * 0.12), 0, 1);
            shadowA *= shadowA;
            double r = 0, g = 0, b = 0, a = shadowA;

            // 2. white tile with a faint top-to-bottom warm gradient and hairline rim
            double d = RoundRect(px - cx, py - cy, half, half, radius);
            double cov = Math.Clamp(0.5 - d, 0, 1);
            if (cov > 0)
            {
                double t = Math.Clamp((py - (cy - half)) / s, 0, 1);
                var tile = Lerp(new Rgb(1, 1, 1), new Rgb(0.95, 0.95, 0.93), t);
                double rim = Math.Clamp(1 - Math.Abs(d + 0.8) / 0.8, 0, 1) * 0.10;
                tile = Lerp(tile, new Rgb(0.55, 0.55, 0.55), rim);
                Over(ref r, ref g, ref b, ref a, tile, cov);

                // 3. logo (premultiplied box-sampled)
                if (px >= lx0 && px < lx0 + ls && py >= ly0 && py < ly0 + ls)
                {
                    double sr = 0, sg = 0, sb = 0, sa = 0;
                    for (int j = 0; j < ss; j++)
                    for (int i = 0; i < ss; i++)
                    {
                        double ux = (x + (i + 0.5) / ss - lx0) / ls, uy = (y + (j + 0.5) / ss - ly0) / ls;
                        int ix = Math.Clamp((int)(ux * LogoSize), 0, LogoSize - 1), iy = Math.Clamp((int)(uy * LogoSize), 0, LogoSize - 1);
                        int o = (iy * LogoSize + ix) * 4;
                        double la = logo[o + 3] / 255.0;
                        sr += logo[o] / 255.0 * la; sg += logo[o + 1] / 255.0 * la; sb += logo[o + 2] / 255.0 * la; sa += la;
                    }
                    double k = 1.0 / (ss * ss);
                    sa *= k * cov;
                    if (sa > 0)
                    {
                        // composite premultiplied logo over the tile
                        r = sr * k * cov + r * (1 - sa); g = sg * k * cov + g * (1 - sa); b = sb * k * cov + b * (1 - sa); a = sa + a * (1 - sa);
                    }
                }
            }

            // 4. health dot (bottom-right) with a white ring
            double dr = s * 0.14;
            double dx = cx + half - dr * 0.8, dy = cy + half - dr * 0.8;
            double dd = Circle(px - dx, py - dy, dr);
            double ring = Math.Clamp(0.5 - dd, 0, 1);
            if (ring > 0) Over(ref r, ref g, ref b, ref a, new Rgb(1, 1, 1), ring);
            double inner = Math.Clamp(0.5 - (dd + Math.Max(1, s * 0.035)), 0, 1);
            if (inner > 0) Over(ref r, ref g, ref b, ref a, dot, inner);

            int oo = (y * n + x) * 4;   // BGRA premultiplied
            buf[oo] = (byte)Math.Round(Math.Clamp(b, 0, 1) * 255);
            buf[oo + 1] = (byte)Math.Round(Math.Clamp(g, 0, 1) * 255);
            buf[oo + 2] = (byte)Math.Round(Math.Clamp(r, 0, 1) * 255);
            buf[oo + 3] = (byte)Math.Round(Math.Clamp(a, 0, 1) * 255);
        }
        return buf;
    }

    static void Over(ref double r, ref double g, ref double b, ref double a, Rgb c, double alpha)
    {
        r = c.R * alpha + r * (1 - alpha); g = c.G * alpha + g * (1 - alpha); b = c.B * alpha + b * (1 - alpha); a = alpha + a * (1 - alpha);
    }
    static Rgb Lerp(Rgb a, Rgb b, double t) => new(a.R + (b.R - a.R) * t, a.G + (b.G - a.G) * t, a.B + (b.B - a.B) * t);
    public static Rgb Mix(Rgb a, Rgb b, double t) => Lerp(a, b, Math.Clamp(t, 0, 1));

    static double RoundRect(double x, double y, double hw, double hh, double r)
    {
        double qx = Math.Abs(x) - hw + r, qy = Math.Abs(y) - hh + r;
        return Math.Sqrt(Math.Pow(Math.Max(qx, 0), 2) + Math.Pow(Math.Max(qy, 0), 2)) + Math.Min(Math.Max(qx, qy), 0) - r;
    }
    static double Circle(double x, double y, double r) => Math.Sqrt(x * x + y * y) - r;
    static double Ellipse(double x, double y, double rx, double ry) { double k = Math.Sqrt(x * x / (rx * rx) + y * y / (ry * ry)); return (k - 1) * Math.Min(rx, ry); }
    static double Segment(double px, double py, (double X, double Y) a, (double X, double Y) b)
    {
        double vx = b.X - a.X, vy = b.Y - a.Y, wx = px - a.X, wy = py - a.Y;
        double t = Math.Clamp((wx * vx + wy * vy) / (vx * vx + vy * vy), 0, 1);
        double ex = wx - vx * t, ey = wy - vy * t;
        return Math.Sqrt(ex * ex + ey * ey);
    }

    /// Minimal PNG encoder (preview / tests only). Un-premultiplies BGRA → RGBA.
    public static byte[] ToPng(byte[] bgra, int n)
    {
        var raw = new byte[n * (n * 4 + 1)];
        for (int y = 0; y < n; y++)
        {
            raw[y * (n * 4 + 1)] = 0;
            for (int x = 0; x < n; x++)
            {
                int i = (y * n + x) * 4, o = y * (n * 4 + 1) + 1 + x * 4;
                double a = bgra[i + 3] / 255.0;
                raw[o] = a > 0 ? (byte)Math.Min(255, bgra[i + 2] / a) : (byte)0;
                raw[o + 1] = a > 0 ? (byte)Math.Min(255, bgra[i + 1] / a) : (byte)0;
                raw[o + 2] = a > 0 ? (byte)Math.Min(255, bgra[i] / a) : (byte)0;
                raw[o + 3] = bgra[i + 3];
            }
        }
        using var ms = new MemoryStream();
        ms.Write(new byte[] { 137, 80, 78, 71, 13, 10, 26, 10 });
        void Chunk(string type, byte[] data)
        {
            var len = BitConverter.GetBytes(data.Length); Array.Reverse(len); ms.Write(len);
            var t = System.Text.Encoding.ASCII.GetBytes(type); ms.Write(t); ms.Write(data);
            var crc = BitConverter.GetBytes(Crc(t.Concat(data).ToArray())); Array.Reverse(crc); ms.Write(crc);
        }
        var ihdr = new byte[13];
        var nb = BitConverter.GetBytes(n); Array.Reverse(nb);
        Array.Copy(nb, 0, ihdr, 0, 4); Array.Copy(nb, 0, ihdr, 4, 4);
        ihdr[8] = 8; ihdr[9] = 6;
        Chunk("IHDR", ihdr);
        using (var z = new MemoryStream())
        {
            using (var zs = new ZLibStream(z, CompressionLevel.Optimal, true)) zs.Write(raw);
            Chunk("IDAT", z.ToArray());
        }
        Chunk("IEND", Array.Empty<byte>());
        return ms.ToArray();
    }

    static uint Crc(byte[] data)
    {
        uint c = 0xFFFFFFFF;
        foreach (var b in data) { c ^= b; for (int k = 0; k < 8; k++) c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1; }
        return c ^ 0xFFFFFFFF;
    }
}
