using System.Text.Json;
using TokPulse.Core;
using Xunit;

namespace TokPulse.Core.Tests;

public sealed class GitHubUpdateTests
{
    private static string Release(bool preview = false) => JsonSerializer.Serialize(new
    {
        tag_name = "v0.10.0", draft = false, prerelease = preview,
        assets = new[]
        {
            new { id = 1, size = 500, name = "TOKPULSE-0.10.0-Windows-x64-Setup.exe", state = "uploaded" },
            new { id = 2, size = 500, name = "TOKPULSE-0.10.0-Windows-x64.zip", state = "uploaded" },
            new { id = 3, size = 200, name = "SHA256SUMS.txt", state = "uploaded" },
        },
    });

    [Theory]
    [InlineData(false, "TOKPULSE-0.10.0-Windows-x64-Setup.exe")]
    [InlineData(true, "TOKPULSE-0.10.0-Windows-x64.zip")]
    public void OffersNewerStableVersionWithMatchingPackage(bool portable, string file)
    {
        var update = Assert.IsType<GitHubUpdate>(GitHubUpdate.Find(Release(), new Version(0, 9, 9, 0), "x64", portable));
        Assert.Equal("0.10.0", update.Version);
        Assert.Equal($"https://github.com/{GitHubUpdate.Repository}/releases/download/v0.10.0/{file}", update.DownloadUri.AbsoluteUri);
    }

    [Fact]
    public void SkipsOlderOrPreviewReleasesAndRequiresMatchingArchitecture()
    {
        Assert.Null(GitHubUpdate.Find(Release(), new Version(0, 10, 0, 0), "x64", false));
        Assert.Null(GitHubUpdate.Find(Release(), new Version(0, 11, 0, 0), "x64", false));
        Assert.Null(GitHubUpdate.Find(Release(preview: true), new Version(0, 9, 9, 0), "x64", false));
        Assert.Throws<InvalidOperationException>(() => GitHubUpdate.Find(Release(), new Version(0, 9, 9), "arm64", false));
    }
}
