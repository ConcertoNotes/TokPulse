using System.Text.Json.Nodes;
using TokPulse.Core;
using Xunit;

namespace TokPulse.Core.Tests;

public sealed class StatusLinePathTests : IDisposable
{
    private readonly string _root = Path.Combine(Path.GetTempPath(), "tokpulse-path-" + Guid.NewGuid(), "用户 data");
    private readonly DateTimeOffset _now = DateTimeOffset.UtcNow;
    private string ConfigDir => Path.Combine(_root, ".claude");
    // On Windows this exercises drive casing and Git Bash's forward slashes as well as a
    // trailing slash. The dot segment also exercises normalization on the macOS test host.
    private string Alias => (OperatingSystem.IsWindows() ? ConfigDir.ToUpperInvariant() : ConfigDir).Replace('\\', '/') + "/./";
    private string StableHelper => Path.Combine(Path.GetPathRoot(_root)!, "Apps", "TokPulse", "tokpulse-statusline.exe");
    private TokPulsePaths Paths => new()
    {
        Home = _root, AppData = Path.Combine(_root, "app"),
        ClaudeDesktopDir = Path.Combine(_root, "desktop"), ManagedClaudeSettings = Path.Combine(_root, "managed.json"),
    };

    public StatusLinePathTests() => Directory.CreateDirectory(ConfigDir);

    private List<StatusLineRecord> Capture(string dir)
    {
        Json.WriteAtomically(Path.Combine(Paths.StatusLineDir, "capture.json"), new JsonObject
        {
            ["schema"] = "tokpulse.statusline/1", ["session"] = "test", ["configDir"] = dir,
            ["capturedAt"] = _now.ToUnixTimeSeconds(),
            ["rateLimits"] = new JsonObject
            {
                ["five_hour"] = new JsonObject { ["usedPercentage"] = 80, ["resetsAt"] = _now.AddHours(2).ToUnixTimeSeconds() },
                ["seven_day"] = new JsonObject { ["usedPercentage"] = 42, ["resetsAt"] = _now.AddDays(3).ToUnixTimeSeconds() },
            },
        });
        return StatusLineReader.Records(Paths.StatusLineDir, _now);
    }

    private ClaudeAuthResult Resolve(List<StatusLineRecord> captures, bool cliAvailable = false) =>
        ClaudeAuthResolver.Resolve(new ClaudeAuthInputs
        {
            ConfigDir = ConfigDir, Sessions = captures, Now = _now,
            CliAvailable = cliAvailable,
            Cli = cliAvailable ? new ClaudeCliStatus(true, "claude.ai", "firstParty", ConfigDir) : null,
            Account = new ClaudeOAuthAccount("user", "org", "u***r@example.com", "claude_pro"),
        });

    [Fact]
    public void DefaultInstallAndBashCaptureProduceQuotaWithoutCli()
    {
        var installer = new StatusLineInstaller(Paths, StableHelper);
        Assert.Empty(installer.EnsureDefault(new[] { ConfigDir }, new HashSet<string>()));
        Assert.Equal(StatusLineInstaller.State.Installed, installer.GetState(ConfigDir));

        var captures = Capture(Alias);
        var auth = Resolve(captures);
        Assert.Equal(AuthMode.OfficialSubscription, auth.State.Mode);
        Assert.Equal(AuthConfidence.Observed, auth.State.Confidence);
        Assert.NotNull(auth.Identity);
        var account = Assert.Single(QuotaAggregator.ClaudeAccounts(new[] { (auth, captures) }, null, _now));
        Assert.Equal(new[] { "five_hour", "seven_day" }, account.Windows.Select(w => w.Id));
        Assert.Equal(20, account.Windows[0].RemainingPercent);
        Assert.Equal(58, account.Windows[1].RemainingPercent);
        Assert.Empty(account.Notes);
    }

    [Fact]
    public void QuotaMatchesCaptureForAlreadyDetectedOfficialAccount()
    {
        var captures = Capture(Alias);
        var auth = Resolve(new(), cliAvailable: true);
        var account = Assert.Single(QuotaAggregator.ClaudeAccounts(new[] { (auth, captures) }, null, _now));
        Assert.Equal(2, account.Windows.Count);
        Assert.Equal(20, account.Windows[0].RemainingPercent);
    }

    [Fact]
    public void OtherDirectoryCaptureCannotSupplyAuthenticationOrQuota()
    {
        var captures = Capture(ConfigDir + "-other");
        Assert.Equal(AuthMode.Unknown, Resolve(captures).State.Mode);
        var auth = Resolve(captures, cliAvailable: true);
        var account = Assert.Single(QuotaAggregator.ClaudeAccounts(new[] { (auth, captures) }, null, _now));
        Assert.Empty(account.Windows);
    }

    [Fact]
    public void EquivalentOptOutRemainsOff()
    {
        var installer = new StatusLineInstaller(Paths, StableHelper);
        Assert.Empty(installer.EnsureDefault(new[] { ConfigDir }, new HashSet<string> { Alias }));
        Assert.Equal(StatusLineInstaller.State.NotInstalled, installer.GetState(ConfigDir));
        Assert.False(File.Exists(Path.Combine(ConfigDir, "settings.json")));
    }

    [Fact]
    public void EquivalentDirectoryPreservesOriginalCommandAcrossRepairAndUninstall()
    {
        const string original = "{\"model\":\"opus\",\"statusLine\":{\"type\":\"command\",\"command\":\"original.sh\",\"padding\":2}}";
        File.WriteAllText(Path.Combine(ConfigDir, "settings.json"), original);
        var installer = new StatusLineInstaller(Paths, StableHelper);
        installer.Install(Alias);
        Assert.Equal(StatusLineInstaller.State.InstalledChained, installer.GetState(ConfigDir));
        Assert.Empty(installer.EnsureDefault(new[] { ConfigDir }, new HashSet<string>()));
        var chains = Json.Load(Paths.StatusLineChainFile).Obj("chains")!;
        Assert.Single(chains);
        Assert.Equal("original.sh", chains.Obj(ConfigDir).Obj("original").Str("command"));
        installer.Uninstall(Alias);
        Assert.Equal(StatusLineInstaller.State.NotInstalled, installer.GetState(ConfigDir));
        Assert.True(JsonNode.DeepEquals(JsonNode.Parse(original), Json.Load(Path.Combine(ConfigDir, "settings.json"))));
    }

    [Theory]
    [InlineData("")]
    [InlineData(" ")]
    [InlineData("\u0000")]
    public void InvalidCapturePathsDoNotMatch(string invalid)
    {
        Assert.False(TokPulsePaths.PathEq(invalid, ConfigDir));
        Assert.False(TokPulsePaths.PathEq(ConfigDir, invalid));
    }

    public void Dispose()
    {
        if (Directory.Exists(Path.GetDirectoryName(_root)!)) Directory.Delete(Path.GetDirectoryName(_root)!, true);
    }
}
