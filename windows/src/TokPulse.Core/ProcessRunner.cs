using System.Diagnostics;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace TokPulse.Core;

/// Short-lived official CLI calls, on demand only (callers throttle). Windows: no console window flashes.
public static class ProcessRunner
{
    public static (int Status, string Stdout)? Run(string exe, IEnumerable<string> args, IDictionary<string, string?>? env, string? cwd, TimeSpan timeout)
    {
        try
        {
            var psi = Start(exe, args, cwd);
            if (env is not null) foreach (var (k, v) in env) { if (v is null) psi.Environment.Remove(k); else psi.Environment[k] = v; }
            psi.RedirectStandardOutput = true; psi.RedirectStandardError = true; psi.RedirectStandardInput = true;
            using var p = Process.Start(psi)!;
            p.StandardInput.Close();
            var sb = new StringBuilder();
            p.OutputDataReceived += (_, e) => { if (e.Data is not null) lock (sb) sb.AppendLine(e.Data); };
            p.ErrorDataReceived += (_, _) => { };
            p.BeginOutputReadLine(); p.BeginErrorReadLine();
            // Wait for exit — not for EOF: CLIs may leave a background child holding the pipe.
            if (!p.WaitForExit((int)timeout.TotalMilliseconds)) { try { p.Kill(true); } catch { } return null; }
            Thread.Sleep(50);
            lock (sb) return (p.ExitCode, sb.ToString());
        }
        catch { return null; }
    }

    /// .cmd / .ps1 shims (npm global installs) must go through cmd.exe.
    internal static ProcessStartInfo Start(string exe, IEnumerable<string> args, string? cwd)
    {
        ProcessStartInfo psi;
        if (OperatingSystem.IsWindows() && (exe.EndsWith(".cmd", StringComparison.OrdinalIgnoreCase) || exe.EndsWith(".bat", StringComparison.OrdinalIgnoreCase)))
        {
            psi = new ProcessStartInfo("cmd.exe") { ArgumentList = { "/d", "/c", exe } };
            foreach (var a in args) psi.ArgumentList.Add(a);
        }
        else
        {
            psi = new ProcessStartInfo(exe);
            foreach (var a in args) psi.ArgumentList.Add(a);
        }
        psi.UseShellExecute = false; psi.CreateNoWindow = true;
        psi.WorkingDirectory = cwd ?? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        return psi;
    }

    public static string? Locate(string name, string home)
    {
        var exts = OperatingSystem.IsWindows() ? new[] { ".exe", ".cmd", ".bat", "" } : new[] { "" };
        var dirs = new List<string>();
        if (OperatingSystem.IsWindows())
        {
            var appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
            var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            dirs.AddRange(new[] { Path.Combine(home, ".local", "bin"), Path.Combine(appData, "npm"), Path.Combine(local, "Programs", "claude"),
                                  Path.Combine(local, "Microsoft", "WinGet", "Links"), Path.Combine(home, "scoop", "shims"), Path.Combine(home, ".bun", "bin") });
        }
        else dirs.AddRange(new[] { Path.Combine(home, ".local", "bin"), "/opt/homebrew/bin", "/usr/local/bin", Path.Combine(home, ".bun", "bin") });
        dirs.AddRange((Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries));
        foreach (var d in dirs)
            foreach (var e in exts)
            {
                var p = Path.Combine(d, name + e);
                if (File.Exists(p)) return p;
            }
        return null;
    }
}

/// `codex app-server` JSON-RPC (official Codex interface for IDEs). Started on demand, closed right after.
public static class CodexAppServer
{
    public sealed record Result(CodexAccount? Account, List<QuotaWindow> Windows, string? RateLimitError, string? PlanType);

    public static Result? Query(string exe, string? codexHome, bool includeRateLimits, TimeSpan? timeout = null)
    {
        var deadline = DateTime.UtcNow + (timeout ?? TimeSpan.FromSeconds(8));
        Process? p = null;
        try
        {
            var psi = ProcessRunner.Start(exe, new[] { "-s", "read-only", "-a", "never", "app-server" }, null);
            if (codexHome is not null) psi.Environment["CODEX_HOME"] = codexHome;
            psi.RedirectStandardInput = true; psi.RedirectStandardOutput = true; psi.RedirectStandardError = true;
            psi.StandardOutputEncoding = Encoding.UTF8;
            p = Process.Start(psi)!;
            p.ErrorDataReceived += (_, _) => { };
            p.BeginErrorReadLine();
            var proc = p;
            void Send(object o) { proc.StandardInput.WriteLine(JsonSerializer.Serialize(o)); proc.StandardInput.Flush(); }
            JsonObject? WaitFor(int id)
            {
                while (DateTime.UtcNow < deadline)
                {
                    var t = proc.StandardOutput.ReadLineAsync();
                    if (!t.Wait(deadline - DateTime.UtcNow) || t.Result is null) return null;
                    try { if (JsonNode.Parse(t.Result) is JsonObject o && o.Num("id") == id) return o; } catch { }
                }
                return null;
            }
            Send(new { id = 1, method = "initialize", @params = new { clientInfo = new { name = "tokpulse", version = "0.1" } } });
            if (WaitFor(1)?["result"] is null) return null;
            Send(new { method = "initialized", @params = new { } });
            Send(new { id = 2, method = "account/read", @params = new { } });
            CodexAccount? account = null;
            if (WaitFor(2).Obj("result").Obj("account") is { } a) account = new CodexAccount(a.Str("type"), Redact.Email(a.Str("email")), a.Str("planType"));
            var windows = new List<QuotaWindow>(); string? err = null, plan = null;
            if (includeRateLimits)
            {
                Send(new { id = 3, method = "account/rateLimits/read", @params = new { } });
                var resp = WaitFor(3);
                if (resp.Obj("error") is { } e) err = e.Str("message");
                else if (resp.Obj("result") is { } r)
                {
                    var rl = r.Obj("rateLimits") ?? r.Obj("rate_limits");
                    var now = DateTimeOffset.UtcNow;
                    foreach (var key in new[] { "primary", "secondary" })
                    {
                        var w = rl.Obj(key);
                        if ((w.Num("usedPercent") ?? w.Num("used_percent")) is not { } used) continue;
                        var mins = (w.Num("windowDurationMins") ?? w.Num("window_minutes")) is { } m ? (int?)m : null;
                        windows.Add(new QuotaWindow { Id = key, Label = QuotaLabels.ForMinutes(mins), UsedPercent = used,
                                                      ResetsAt = DateParse.Flexible(w!["resetsAt"] ?? w["resets_at"]), WindowMinutes = mins,
                                                      ObservedAt = now, Source = QuotaDataSource.CodexAppServer });
                    }
                    plan = rl.Str("planType") ?? rl.Str("plan_type");
                }
            }
            return new Result(account, windows, err, plan);
        }
        catch { return null; }
        finally
        {
            try { p?.StandardInput.Close(); } catch { }
            try { if (p is { HasExited: false }) p.Kill(true); } catch { }
            p?.Dispose();
        }
    }
}
