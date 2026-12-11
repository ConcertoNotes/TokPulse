using System.Diagnostics;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace TokPulse.Core;

/// Short-lived official CLI calls, on demand only (callers throttle). Windows: no console window flashes.
public static class ProcessRunner
{
    public static (int Status, string Stdout)? Run(string exe, IEnumerable<string> args, IDictionary<string, string?>? env,
                                                  string? cwd, TimeSpan timeout, Encoding? stdoutEncoding = null)
    {
        try
        {
            var psi = Start(exe, args, cwd);
            if (env is not null) foreach (var (k, v) in env) { if (v is null) psi.Environment.Remove(k); else psi.Environment[k] = v; }
            psi.RedirectStandardOutput = true; psi.RedirectStandardError = true; psi.RedirectStandardInput = true;
            psi.StandardOutputEncoding = stdoutEncoding;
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
    public sealed record Result(CodexAccount? Account, List<QuotaWindow> Windows, string? RateLimitError, string? PlanType)
    {
        internal ClientQuotaStatus QuotaStatus { get; init; } = ClientQuotaStatus.Unavailable;
        internal bool? OrdinaryUsageAllowed { get; init; }
        internal ClientQuotaReading QuotaReading => new(QuotaStatus)
        {
            Windows = Windows, Plan = PlanType, ObservedAt = Windows.Select(w => (DateTimeOffset?)w.ObservedAt).Max(),
            OrdinaryUsageAllowed = OrdinaryUsageAllowed,
        };
    }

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
            Send(new { id = 2, method = "account/read", @params = new { refreshToken = false } });
            if (WaitFor(2).Obj("result") is not { } accountResponse) return null;
            CodexAccount? account = null;
            if (accountResponse.Obj("account") is { } a)
            {
                account = new CodexAccount(a.Str("type"), Redact.Email(a.Str("email")), a.Str("planType"))
                {
                    UserKey = (accountResponse.Str("userId") ?? a.Str("email")) is { } user ? Redact.Hash(user) : null,
                    AccountKey = accountResponse.Obj("workspaceRouting").Str("chatgptAccountId") is { } workspace ? Redact.Hash(workspace) : null,
                };
            }
            var result = new Result(account, [], null, null);
            if (accountResponse.ContainsKey("account") && accountResponse["account"] is null)
                return result with { QuotaStatus = ClientQuotaStatus.SignInRequired };
            if (account?.Type == "apiKey") return result with { QuotaStatus = ClientQuotaStatus.ApiMode };
            if (!includeRateLimits || account?.Type != "chatgpt") return result;
            Send(new { id = 3, method = "account/rateLimits/read", @params = new { } });
            var response = WaitFor(3);
            if (response.Obj("error") is { } e)
            {
                return result with
                {
                    RateLimitError = e.Str("message"),
                    QuotaStatus = e.Obj("data").Str("reason") == "usageUnavailable" ? ClientQuotaStatus.NoQuota : ClientQuotaStatus.Unavailable,
                };
            }
            if (response.Obj("result") is not { } payload) return result;
            if (payload.Str("accountId") is { } id)
            {
                var key = Redact.Hash(id);
                if (account.AccountKey is { } expected && expected != key) return result;
                result = result with { Account = account with { AccountKey = key } };
            }
            var (windows, plan) = RateLimits(payload, DateTimeOffset.UtcNow);
            return result with
            {
                Windows = windows, PlanType = plan, QuotaStatus = windows.Count > 0 ? ClientQuotaStatus.Available : ClientQuotaStatus.NoQuota,
                OrdinaryUsageAllowed = payload["ordinaryUsageAllowed"] is JsonValue flag && flag.TryGetValue<bool>(out var allowed) ? allowed : null,
            };
        }
        catch { return null; }
        finally
        {
            try { p?.StandardInput.Close(); } catch { }
            try { if (p is { HasExited: false }) p.Kill(true); } catch { }
            p?.Dispose();
        }
    }

    internal static (List<QuotaWindow> Windows, string? Plan) RateLimits(JsonObject payload, DateTimeOffset now)
    {
        var legacy = payload.Obj("rateLimits") ?? payload.Obj("rate_limits");
        var entries = (payload.Obj("rateLimitsByLimitId") ?? payload.Obj("rate_limits_by_limit_id") ?? new JsonObject())
            .Where(pair => pair.Value is JsonObject).ToDictionary(pair => pair.Key, pair => (JsonObject)pair.Value!, StringComparer.Ordinal);
        if (legacy is not null) entries.TryAdd(legacy.Str("limitId") ?? legacy.Str("limit_id") ?? "codex", legacy);
        var windows = entries.OrderBy(pair => pair.Key != "codex").ThenBy(pair => pair.Key, StringComparer.Ordinal)
            .SelectMany(pair => QuotaWindows(pair.Value, pair.Key, QuotaDataSource.CodexAppServer, now)).ToList();
        var primary = entries.GetValueOrDefault("codex") ?? legacy;
        return (windows, primary.Str("planType") ?? primary.Str("plan_type"));
    }

    internal static List<QuotaWindow> QuotaWindows(JsonObject bucket, string limitId, QuotaDataSource source, DateTimeOffset at)
    {
        var windows = new List<QuotaWindow>();
        var name = bucket.Str("limitName") ?? bucket.Str("limit_name") ?? limitId;
        foreach (var key in new[] { "primary", "secondary" })
        {
            var w = bucket.Obj(key);
            if ((w.Num("usedPercent") ?? w.Num("used_percent")) is not { } used ||
                !double.IsFinite(used) || used < 0 || used > 100) continue;
            var minutes = (w.Num("windowDurationMins") ?? w.Num("window_minutes")) is >= 1 and <= int.MaxValue and var m &&
                          Math.Truncate(m) == m ? (int?)m : null;
            var reset = DateParse.Flexible(w!["resetsAt"] ?? w["resets_at"]);
            if (reset is null && w.Num("resets_in_seconds") is >= 0 and <= int.MaxValue and var seconds) reset = at.AddSeconds(seconds);
            string period = minutes is null ? (key == "primary" ? "主额度" : "第二额度") : QuotaLabels.ForMinutes(minutes);
            windows.Add(new QuotaWindow
            {
                Id = limitId == "codex" ? key : $"{limitId}:{key}", Label = limitId == "codex" ? period : $"{name} · {period}",
                UsedPercent = used, WindowMinutes = minutes, ResetsAt = reset, ObservedAt = at, Source = source,
            });
        }
        return windows;
    }
}
