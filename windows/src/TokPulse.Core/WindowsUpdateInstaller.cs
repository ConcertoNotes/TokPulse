using System.Diagnostics;
using System.IO.Compression;
using System.Text.Json;
using Microsoft.Win32;

namespace TokPulse.Core;

/// Both installed and portable copies use the release ZIP for an atomic directory swap.
/// Existing uninstall files and other local files are retained; user data lives elsewhere.
public static class WindowsUpdateInstaller
{
    public sealed record Plan(string Version, string Target, string Staged, string Backup, string Workspace, int ParentPid)
    {
        public string File => Path.Combine(Workspace, "plan.json");
        public string Ready => Path.Combine(Workspace, "helper-ready");
        public string Launched => Path.Combine(Workspace, "app-ready");
    }

    public static async Task<Plan> PrepareAsync(GitHubUpdate update, string target, string updatesDirectory,
                                               IProgress<UpdateProgress>? progress, CancellationToken cancel)
    {
        target = Path.TrimEndingDirectorySeparator(Path.GetFullPath(target));
        var parent = Directory.GetParent(target)?.FullName ?? throw new InvalidOperationException("当前安装位置无法更新。");
        if (!System.IO.File.Exists(Path.Combine(target, "TokPulse.exe")) || (System.IO.File.GetAttributes(target) & FileAttributes.ReparsePoint) != 0)
            throw new InvalidOperationException("当前安装位置无法更新，请将 TOKPULSE 放到有写入权限的文件夹。");
        var id = Guid.NewGuid().ToString("N");
        var container = Path.Combine(parent, ".tokpulse-update-" + id);
        var work = Path.Combine(updatesDirectory, id);
        var plan = new Plan(update.Version, target, Path.Combine(container, "New"), Path.Combine(container, "Previous"), work, Environment.ProcessId);
        Directory.CreateDirectory(work);
        try
        {
            Directory.CreateDirectory(container); // check write access before downloading
            var package = await UpdateDownload.PackageAsync(update, work, progress, cancel);
            progress?.Report(new("正在准备安装…"));
            await Task.Run(() =>
            {
                CopyDirectory(target, plan.Staged, cancel);
                ExtractPackage(package, plan.Staged, cancel);
                ValidateApplication(plan.Staged, plan.Version);
            }, cancel);
            await System.IO.File.WriteAllTextAsync(plan.File, JsonSerializer.Serialize(plan), cancel);
            return plan;
        }
        catch { Discard(plan); throw; }
    }

    public static async Task StartHelperAsync(Plan plan, string currentDirectory, CancellationToken cancel)
    {
        var helper = Path.Combine(plan.Workspace, "tokpulse-updater.exe");
        System.IO.File.Copy(Path.Combine(currentDirectory, "tokpulse-cli.exe"), helper);
        using var process = Process.Start(ProcessRunner.Start(helper, new[] { "apply-update", "--plan", plan.File }, plan.Workspace))
            ?? throw new InvalidOperationException("无法启动更新程序。");
        try
        {
            var deadline = DateTime.UtcNow.AddSeconds(10);
            while (!System.IO.File.Exists(plan.Ready))
            {
                if (process.HasExited || DateTime.UtcNow >= deadline) throw new InvalidOperationException("无法启动更新程序，当前版本已保留。");
                await Task.Delay(100, cancel);
            }
        }
        catch { if (!process.HasExited) process.Kill(true); throw; }
    }

    public static void Discard(Plan plan)
    {
        try { Directory.Delete(Path.GetDirectoryName(plan.Staged)!, true); } catch { }
        try { Directory.Delete(plan.Workspace, true); } catch { }
    }

    public static void ExtractPackage(string archive, string directory, CancellationToken cancel = default)
    {
        using var zip = ZipFile.OpenRead(archive);
        if (!zip.Entries.Any(e => e.FullName == "TokPulse.exe") || !zip.Entries.Any(e => e.FullName == "tokpulse-cli.exe"))
            throw new InvalidOperationException("更新包缺少应用文件。");
        foreach (var entry in zip.Entries)
        {
            cancel.ThrowIfCancellationRequested();
            var destination = Path.GetFullPath(Path.Combine(directory, entry.FullName));
            if (!destination.StartsWith(Path.GetFullPath(directory) + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase) ||
                ((entry.ExternalAttributes >> 16) & 0xF000) == 0xA000)
                throw new InvalidOperationException("更新包包含无效路径。");
        }
        zip.ExtractToDirectory(directory, overwriteFiles: true);
    }

    private static void CopyDirectory(string from, string to, CancellationToken cancel)
    {
        Directory.CreateDirectory(to);
        foreach (var item in new DirectoryInfo(from).EnumerateFileSystemInfos())
        {
            cancel.ThrowIfCancellationRequested();
            if ((item.Attributes & FileAttributes.ReparsePoint) != 0) throw new InvalidOperationException("安装目录包含链接，无法安全更新。");
            var destination = Path.Combine(to, item.Name);
            if (item is DirectoryInfo) CopyDirectory(item.FullName, destination, cancel);
            else System.IO.File.Copy(item.FullName, destination);
        }
    }

    private static void ValidateApplication(string directory, string version)
    {
        var file = FileVersionInfo.GetVersionInfo(Path.Combine(directory, "TokPulse.exe"));
        var actual = file.ProductVersion?.Split('+')[0];
        if (actual != version || !System.IO.File.Exists(Path.Combine(directory, "tokpulse-cli.exe")))
            throw new InvalidOperationException("更新包的应用版本不匹配，已停止安装。");
    }

    public static async Task<int> ApplyAsync(string file)
    {
        var plan = JsonSerializer.Deserialize<Plan>(await System.IO.File.ReadAllTextAsync(file)) ?? throw new InvalidOperationException("更新计划无效。");
        if (plan.ParentPid <= 0 || plan.ParentPid == Environment.ProcessId || Path.GetFullPath(plan.File) != Path.GetFullPath(file) ||
            Path.GetDirectoryName(plan.Staged) != Path.GetDirectoryName(plan.Backup) ||
            Path.GetDirectoryName(Path.GetDirectoryName(plan.Staged)) != Path.GetDirectoryName(plan.Target) ||
            plan.Target == plan.Staged || plan.Target == plan.Backup) return 2;
        var parentExited = false;
        try
        {
            ValidateApplication(plan.Staged, plan.Version);
            await System.IO.File.WriteAllTextAsync(plan.Ready, "ready");
            try
            {
                using var parent = Process.GetProcessById(plan.ParentPid);
                using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(60));
                await parent.WaitForExitAsync(timeout.Token);
            }
            catch (ArgumentException) { } // parent already exited
            parentExited = true;
            ValidateApplication(plan.Staged, plan.Version);
            await SwapAsync(plan, async target =>
            {
                using var process = Launch(target, new[] { "--update-ready", plan.Launched });
                var deadline = DateTime.UtcNow.AddSeconds(30);
                while (!System.IO.File.Exists(plan.Launched))
                {
                    if (process.HasExited || DateTime.UtcNow >= deadline)
                    {
                        if (!process.HasExited) { process.Kill(true); await process.WaitForExitAsync(); }
                        throw new InvalidOperationException("新版未能启动。");
                    }
                    await Task.Delay(100);
                }
            });
            UpdateUninstallVersion(plan.Target, plan.Version);
            try { Directory.Delete(Path.GetDirectoryName(plan.Staged)!, true); } catch { }
            // The helper itself is still running from Workspace; clean its downloads, retain
            // the tiny plan/result until the next update or normal OS cleanup.
            foreach (var path in Directory.EnumerateFiles(plan.Workspace))
                if (path != Environment.ProcessPath) try { System.IO.File.Delete(path); } catch { }
            return 0;
        }
        catch (Exception error)
        {
            await System.IO.File.WriteAllTextAsync(Path.Combine(plan.Workspace, "error.txt"), error.ToString());
            if (parentExited) try { Launch(plan.Target, new[] { "--update-failed" }).Dispose(); } catch { }
            return 1;
        }
    }

    public static async Task SwapAsync(Plan plan, Func<string, Task> launch)
    {
        await MoveAsync(plan.Target, plan.Backup);
        try
        {
            await MoveAsync(plan.Staged, plan.Target);
            await launch(plan.Target);
        }
        catch
        {
            if (Directory.Exists(plan.Target)) await MoveAsync(plan.Target, plan.Staged);
            await MoveAsync(plan.Backup, plan.Target);
            throw;
        }
    }

    private static async Task MoveAsync(string from, string to)
    {
        // The status line helper or antivirus may briefly hold a file after app shutdown.
        var deadline = DateTime.UtcNow.AddSeconds(15);
        while (true)
        {
            try { Directory.Move(from, to); return; }
            catch (IOException) when (DateTime.UtcNow < deadline) { await Task.Delay(200); }
        }
    }

    private static Process Launch(string target, string[] arguments) =>
        Process.Start(ProcessRunner.Start(Path.Combine(target, "TokPulse.exe"), arguments, target))
            ?? throw new InvalidOperationException("无法启动 TOKPULSE。");

    private static void UpdateUninstallVersion(string target, string version)
    {
        if (!OperatingSystem.IsWindows()) return;
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Uninstall\{6E0D8C52-6B2B-4C1B-9F3E-7C1A5D2B9A41}_is1", writable: true);
            if (key?.GetValue("Inno Setup: App Path") is string path && TokPulsePaths.PathEq(path, target)) key.SetValue("DisplayVersion", version);
        }
        catch { } // the app reports its own version independently of optional uninstall metadata
    }
}
