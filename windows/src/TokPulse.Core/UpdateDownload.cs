using System.Diagnostics;
using System.Security.Cryptography;

namespace TokPulse.Core;

public sealed record UpdateProgress(string Message, double? Fraction = null);

public static class UpdateDownload
{
    private static readonly HttpClient Client = new() { Timeout = TimeSpan.FromMinutes(15) };

    public static async Task<string> PackageAsync(GitHubUpdate update, string directory, IProgress<UpdateProgress>? progress, CancellationToken cancel)
    {
        progress?.Report(new("正在获取更新校验信息…"));
        var manifest = await AssetAsync(update.Checksums, update, directory, null, cancel);
        var hash = Checksum(await File.ReadAllTextAsync(manifest, cancel), update.Package.Name);
        var file = await AssetAsync(update.Package, update, directory, progress, cancel);
        progress?.Report(new("正在校验更新文件…"));
        if (!string.Equals(await Sha256Async(file, cancel), hash, StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("更新文件校验失败，已停止安装。请重新下载更新。");
        return file;
    }

    public static string Checksum(string manifest, string name)
    {
        var hashes = new List<string>();
        foreach (var line in manifest.Split('\n'))
        {
            var parts = line.Trim().Split((char[]?)null, 2, StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length == 2 && parts[1].Trim().TrimStart('*') == name) hashes.Add(parts[0]);
        }
        if (hashes.Count != 1 || hashes[0].Length != 64 || !hashes[0].All(Uri.IsHexDigit))
            throw new InvalidOperationException("更新文件缺少有效的 SHA-256 校验信息。");
        return hashes[0].ToLowerInvariant();
    }

    public static async Task<string> Sha256Async(string path, CancellationToken cancel = default)
    {
        await using var file = File.OpenRead(path);
        return Convert.ToHexString(await SHA256.HashDataAsync(file, cancel)).ToLowerInvariant();
    }

    private static async Task<string> AssetAsync(GitHubUpdate.Asset asset, GitHubUpdate update, string directory,
                                                 IProgress<UpdateProgress>? progress, CancellationToken cancel)
    {
        using var downloadTimeout = CancellationTokenSource.CreateLinkedTokenSource(cancel);
        downloadTimeout.CancelAfter(TimeSpan.FromMinutes(15));
        cancel = downloadTimeout.Token;
        var path = Path.Combine(directory, asset.Name);
        var endpoint = $"repos/{GitHubUpdate.Repository}/releases/assets/{asset.Id}";
        try
        {
            await using var output = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.Read, 81920, true);
            if (update.RequiresAuthentication)
            {
                var gh = GitHubUpdate.LocateGitHubCli() ?? throw new InvalidOperationException("请安装 GitHub CLI 并运行 gh auth login 后重试。");
                var start = ProcessRunner.Start(gh, new[] { "api", "--hostname", "github.com", endpoint, "-H", "Accept: application/octet-stream" }, directory);
                start.Environment["GH_PROMPT_DISABLED"] = "1";
                start.RedirectStandardOutput = true; start.RedirectStandardError = true; start.RedirectStandardInput = true;
                using var process = Process.Start(start) ?? throw new InvalidOperationException("无法开始下载更新。");
                process.StandardInput.Close();
                using var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancel);
                deadline.CancelAfter(TimeSpan.FromMinutes(15));
                using var registration = deadline.Token.Register(() => { try { if (!process.HasExited) process.Kill(true); } catch { } });
                var errors = process.StandardError.ReadToEndAsync(deadline.Token);
                await CopyAsync(process.StandardOutput.BaseStream, output, asset.Size, progress, deadline.Token);
                await process.WaitForExitAsync(deadline.Token);
                await errors;
                if (process.ExitCode != 0) throw new InvalidOperationException("更新下载失败，请检查网络和 GitHub 登录后重试。");
            }
            else
            {
                using var request = new HttpRequestMessage(HttpMethod.Get, $"https://api.github.com/{endpoint}");
                request.Headers.UserAgent.ParseAdd("TokPulse"); request.Headers.Accept.ParseAdd("application/octet-stream");
                using var response = await Client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancel);
                response.EnsureSuccessStatusCode();
                await using var input = await response.Content.ReadAsStreamAsync(cancel);
                await CopyAsync(input, output, asset.Size, progress, cancel);
            }
            await output.FlushAsync(cancel);
            if (output.Length != asset.Size) throw new InvalidOperationException("更新文件未下载完整，请重试。");
            return path;
        }
        catch { try { File.Delete(path); } catch { } throw; }
    }

    private static async Task CopyAsync(Stream input, Stream output, long size, IProgress<UpdateProgress>? progress, CancellationToken cancel)
    {
        var bytes = new byte[81920]; long total = 0; var last = -1;
        int read;
        while ((read = await input.ReadAsync(bytes, cancel)) != 0)
        {
            await output.WriteAsync(bytes.AsMemory(0, read), cancel);
            total += read;
            if (total > size) throw new InvalidOperationException("更新文件大小异常，已停止下载。");
            var percent = (int)(100 * total / size);
            if (percent != last) { last = percent; progress?.Report(new("正在下载更新…", (double)total / size)); }
        }
    }
}
