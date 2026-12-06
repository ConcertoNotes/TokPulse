using TokPulse.Core;
using TokPulse.Win32;
using Xunit;

namespace TokPulse.Core.Tests;

public class PetRendererTests
{
    [Theory]
    [InlineData(48)] [InlineData(72)] [InlineData(96)]
    public void TransparentOutsideOpaqueTile(int body)
    {
        var n = PetRenderer.CanvasSize(body);
        var px = PetRenderer.Render(body, PetRenderer.HealthColor(HealthLevel.Ok));
        Assert.Equal(n * n * 4, px.Length);
        byte A(int x, int y) => px[(y * n + x) * 4 + 3];
        Assert.Equal(0, A(0, 0));                         // corners fully transparent → click-through
        Assert.Equal(0, A(n - 1, 0));
        Assert.Equal(255, A(n / 2, n / 2 - body / 3));    // tile is opaque
        for (int i = 0; i < px.Length; i += 4)            // premultiplied: colour ≤ alpha
            Assert.True(px[i] <= px[i + 3] && px[i + 1] <= px[i + 3] && px[i + 2] <= px[i + 3]);
    }

    [Fact]
    public void LogoIsEmbeddedAndDrawn()
    {
        int body = 96, n = PetRenderer.CanvasSize(body);
        var px = PetRenderer.Render(body, PetRenderer.HealthColor(HealthLevel.Ok));
        // The logo's green wing/perch must make some tile pixels clearly non-white.
        int colored = 0;
        for (int i = 0; i < px.Length; i += 4) if (px[i + 3] == 255 && Math.Abs(px[i + 1] - px[i + 2]) > 40) colored++;
        Assert.True(colored > 200, $"logo pixels: {colored}");
    }

    [Fact]
    public void WritesPreview()
    {
        var dir = Path.Combine(Path.GetTempPath(), "tokpulse-pet-preview");
        Directory.CreateDirectory(dir);
        foreach (var h in new[] { HealthLevel.Ok, HealthLevel.Warning, HealthLevel.Critical, HealthLevel.Unknown })
        {
            int body = 72; var n = PetRenderer.CanvasSize(body);   // ≈ 48 DIP at 150 %
            File.WriteAllBytes(Path.Combine(dir, $"pet-{h}.png"), PetRenderer.ToPng(PetRenderer.Render(body, PetRenderer.HealthColor(h)), n));
        }
        Assert.True(File.Exists(Path.Combine(dir, "pet-Ok.png")));
    }
}
