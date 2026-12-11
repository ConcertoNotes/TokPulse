using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using TokPulse.Core;

namespace TokPulse.App;

internal static class ToolIcons
{
    public static UIElement Icon(ProviderFamily family, double size)
    {
        string name = family switch
        {
            ProviderFamily.Kimi => "kimi-code",
            ProviderFamily.Gemini => "gemini-cli",
            ProviderFamily.Codex when Ui.Dark => "codex-dark",
            ProviderFamily.Copilot => Ui.Dark ? "copilot-dark" : "copilot-cli",
            _ => family.ToString().ToLowerInvariant(),
        };
        var file = Path.Combine(AppContext.BaseDirectory, "Assets", "ProviderIcons", name + ".png");
        return new Image
        {
            Source = new BitmapImage(new Uri(file)) { DecodePixelWidth = (int)(size * 3) },
            Width = size, Height = size, Stretch = Stretch.Uniform, VerticalAlignment = VerticalAlignment.Center,
        };
    }

    public static ProviderFamily FamilyOf(ClientKind client) => client is ClientKind.ClaudeCode or ClientKind.ClaudeDesktop
        ? ProviderFamily.Claude : ProviderFamily.Codex;
}
