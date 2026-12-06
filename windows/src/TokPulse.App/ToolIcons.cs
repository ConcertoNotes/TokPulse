using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using TokPulse.Core;
using TokPulse.Win32;
using Windows.UI;

namespace TokPulse.App;

/// Official tool icons read from the apps installed on this PC (MSIX package logo first, then the exe icon);
/// a neutral monogram when the app is not installed. Nothing is bundled.
internal static class ToolIcons
{
    private static readonly Dictionary<ProviderFamily, Uri?> _cache = new();

    private static Uri? Resolve(ProviderFamily f)
    {
        if (_cache.TryGetValue(f, out var u)) return u;
        Uri? result = null;
        try
        {
            // Store / MSIX installs expose their logo through the package manager (no admin rights needed).
            var keys = f == ProviderFamily.Claude ? new[] { "Claude" } : new[] { "Codex", "OpenAI.ChatGPT" };
            var pm = new Windows.Management.Deployment.PackageManager();
            var pkg = pm.FindPackagesForUser(string.Empty)
                        .FirstOrDefault(p => keys.Any(k => p.Id.Name.Contains(k, StringComparison.OrdinalIgnoreCase)));
            if (pkg?.Logo is { } logo) result = logo;
        }
        catch { }
        if (result is null && ToolIconExtractor.CachedPng(f, Path.Combine(App.Current.Paths.AppData, "icons")) is { } png) result = new Uri(png);
        _cache[f] = result;
        return result;
    }

    public static UIElement Icon(ProviderFamily f, double size)
    {
        if (Resolve(f) is { } uri)
            return new Image { Source = new BitmapImage(uri) { DecodePixelWidth = (int)(size * 2) }, Width = size, Height = size, Stretch = Stretch.Uniform };
        return new Border
        {
            Width = size * 0.84, Height = size * 0.84, Margin = new Thickness(size * 0.08), CornerRadius = new CornerRadius(size * 0.2),
            Background = Ui.Brush(f == ProviderFamily.Claude ? Ui.Coral : Color.FromArgb(255, 38, 38, 38)),
            Child = new TextBlock { Text = f == ProviderFamily.Claude ? "C" : ">_", FontSize = size * 0.4, FontWeight = FontWeights.Bold,
                                    Foreground = new SolidColorBrush(Colors.White), HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center },
        };
    }

    public static ProviderFamily FamilyOf(ClientKind c) => c is ClientKind.ClaudeCode or ClientKind.ClaudeDesktop ? ProviderFamily.Claude : ProviderFamily.Codex;
}
