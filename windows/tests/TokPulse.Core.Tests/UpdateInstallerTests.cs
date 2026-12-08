using System.IO.Compression;
using TokPulse.Core;
using Xunit;

namespace TokPulse.Core.Tests;

public sealed class UpdateInstallerTests : IDisposable
{
    private readonly string _root = Path.Combine(Path.GetTempPath(), "tokpulse-update-test-" + Guid.NewGuid().ToString("N"));
    public UpdateInstallerTests() => Directory.CreateDirectory(_root);
    public void Dispose() { try { Directory.Delete(_root, true); } catch { } }

    [Fact]
    public async Task ChecksumValidationRejectsAmbiguousOrMalformedManifest()
    {
        var hash = new string('a', 64);
        Assert.Equal(hash, UpdateDownload.Checksum($"{hash}  package.zip\n", "package.zip"));
        Assert.Equal(hash, UpdateDownload.Checksum($"{hash.ToUpperInvariant()} *package.zip\r\n", "package.zip"));
        foreach (var manifest in new[] { $"{hash} other.zip", "bad package.zip", $"{hash} package.zip\n{hash} package.zip" })
            Assert.Throws<InvalidOperationException>(() => UpdateDownload.Checksum(manifest, "package.zip"));
        var file = Path.Combine(_root, "file");
        await File.WriteAllTextAsync(file, "abc");
        Assert.Equal("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", await UpdateDownload.Sha256Async(file));
    }

    private WindowsUpdateInstaller.Plan Plan()
    {
        var container = Path.Combine(_root, "staging");
        var plan = new WindowsUpdateInstaller.Plan("0.1.6", Path.Combine(_root, "installed"), Path.Combine(container, "new"),
            Path.Combine(container, "backup"), Path.Combine(_root, "work"), 99999);
        Directory.CreateDirectory(plan.Target); Directory.CreateDirectory(plan.Staged);
        File.WriteAllText(Path.Combine(plan.Target, "version"), "old");
        File.WriteAllText(Path.Combine(plan.Staged, "version"), "new");
        return plan;
    }

    [Fact]
    public async Task SwapRetainsBackupUntilNewAppStarts()
    {
        var plan = Plan();
        await WindowsUpdateInstaller.SwapAsync(plan, target =>
        {
            Assert.Equal("new", File.ReadAllText(Path.Combine(target, "version")));
            Assert.Equal("old", File.ReadAllText(Path.Combine(plan.Backup, "version")));
            return Task.CompletedTask;
        });
        Assert.Equal("new", File.ReadAllText(Path.Combine(plan.Target, "version")));
    }

    [Fact]
    public async Task StartupFailureRestoresOriginal()
    {
        var plan = Plan();
        await Assert.ThrowsAsync<InvalidOperationException>(() => WindowsUpdateInstaller.SwapAsync(plan,
            _ => throw new InvalidOperationException("failed startup")));
        Assert.Equal("old", File.ReadAllText(Path.Combine(plan.Target, "version")));
        Assert.Equal("new", File.ReadAllText(Path.Combine(plan.Staged, "version")));
    }

    [Theory]
    [InlineData("../escaped")]
    [InlineData("/absolute")]
    public void ZipExtractionRejectsTraversalBeforeWriting(string entry)
    {
        var archive = Path.Combine(_root, "package.zip");
        using (var zip = ZipFile.Open(archive, ZipArchiveMode.Create))
        {
            zip.CreateEntry("TokPulse.exe"); zip.CreateEntry("tokpulse-cli.exe"); zip.CreateEntry(entry);
        }
        var dest = Path.Combine(_root, "extract"); Directory.CreateDirectory(dest);
        Assert.Throws<InvalidOperationException>(() => WindowsUpdateInstaller.ExtractPackage(archive, dest));
        Assert.Empty(Directory.EnumerateFiles(dest));
        Assert.False(File.Exists(Path.Combine(_root, "escaped")));
    }
}
