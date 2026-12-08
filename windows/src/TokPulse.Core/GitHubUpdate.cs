using System.Net;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace TokPulse.Core;

public sealed record GitHubUpdate(string Version, Uri DownloadUri, GitHubUpdate.Asset Package,
                                  GitHubUpdate.Asset Checksums, bool RequiresAuthentication = false)
{
    public const string Repository = "ConcertoNotes/TokPulse";
    public static readonly Uri ReleasesPage = new($"https://github.com/{Repository}/releases");
    private const string Endpoint = $"repos/{Repository}/releases/latest";
    private static readonly HttpClient Client = new() { Timeout = TimeSpan.FromSeconds(12) };

    public static async Task<GitHubUpdate?> CheckAsync(Version installed, string architecture, bool portable)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, $"https://api.github.com/{Endpoint}");
        request.Headers.UserAgent.ParseAdd($"TokPulse/{installed.ToString(3)}");
        request.Headers.Accept.ParseAdd("application/vnd.github+json");
        using var response = await Client.SendAsync(request).ConfigureAwait(false);
        if (response.StatusCode == HttpStatusCode.NotFound)
        {
            // GitHub returns 404 for unauthenticated access to a private repository.
            var authorizedJson = await Task.Run(ReadWithGitHubCli).ConfigureAwait(false);
            if (authorizedJson is null)
                throw new InvalidOperationException($"请安装 GitHub CLI 并运行 gh auth login，使用有权访问 {Repository} 的账号。");
            return Find(authorizedJson, installed, architecture, portable) is { } update ? update with { RequiresAuthentication = true } : null;
        }
        response.EnsureSuccessStatusCode();
        return Find(await response.Content.ReadAsStringAsync().ConfigureAwait(false), installed, architecture, portable);
    }

    public static GitHubUpdate? Find(string json, Version installed, string architecture, bool portable)
    {
        var release = JsonSerializer.Deserialize<Release>(json) ?? throw new JsonException();
        if (release.Draft || release.Prerelease) return null;

        var tag = release.TagName;
        if (tag is null || !tag.StartsWith('v') || !TryParseVersion(tag[1..], out var published))
            throw new InvalidOperationException("无法识别 GitHub 发布的版本号。");
        if (published <= new System.Version(installed.Major, installed.Minor, installed.Build)) return null;

        var version = published.ToString(3);
        var suffix = portable ? ".zip" : "-Setup.exe";
        var asset = $"TOKPULSE-{version}-Windows-{architecture}{suffix}";
        var package = release.Assets?.FirstOrDefault(a => a.Name == asset && a.State == "uploaded" && a.Id > 0 && a.Size > 0);
        var checksums = release.Assets?.FirstOrDefault(a => a.Name == "SHA256SUMS.txt" && a.State == "uploaded" && a.Id > 0 && a.Size > 0 && a.Size < 65536);
        if (package is null || checksums is null)
            throw new InvalidOperationException("新版暂时没有适合本机的 Windows 安装包。");

        return new GitHubUpdate(version, new Uri($"{ReleasesPage}/download/{tag}/{asset}"), package, checksums);
    }

    private static bool TryParseVersion(string text, out Version version)
    {
        if (System.Version.TryParse(text, out var parsed) && parsed.Build >= 0 && parsed.Revision < 0 && parsed.ToString(3) == text)
        {
            version = parsed;
            return true;
        }
        version = new Version();
        return false;
    }

    internal static string? LocateGitHubCli()
    {
        var standardPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "GitHub CLI", "gh.exe");
        return File.Exists(standardPath) ? standardPath : ProcessRunner.Locate("gh", Environment.GetFolderPath(Environment.SpecialFolder.UserProfile));
    }

    private static string? ReadWithGitHubCli()
    {
        var gh = LocateGitHubCli();
        if (gh is null) return null;
        var environment = new Dictionary<string, string?> { ["GH_PROMPT_DISABLED"] = "1" };
        var result = ProcessRunner.Run(gh, new[] { "api", "--hostname", "github.com", Endpoint }, environment, null, TimeSpan.FromSeconds(12));
        return result is { Status: 0 } output ? output.Stdout : null;
    }

    private sealed record Release([property: JsonPropertyName("tag_name")] string? TagName,
                                  [property: JsonPropertyName("draft")] bool Draft,
                                  [property: JsonPropertyName("prerelease")] bool Prerelease,
                                  [property: JsonPropertyName("assets")] Asset[]? Assets);
    public sealed record Asset([property: JsonPropertyName("id")] long Id, [property: JsonPropertyName("name")] string Name,
                               [property: JsonPropertyName("size")] long Size, [property: JsonPropertyName("state")] string State);
}
