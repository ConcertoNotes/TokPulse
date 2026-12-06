// tokpulse-statusline (Windows) — same contract as macos/Sources/tokpulse-statusline:
// keep only whitelisted fields (rate_limits.<window>.used_percentage/resets_at, gateway marker,
// auth env-var presence, masked base-URL host), write them atomically, then pass the untouched stdin
// to the user's original status line command and forward its stdout / exit code.
// Never reads, stores or prints credentials or conversation content. No reflection (AOT-safe).
using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

string? Arg(string n) { var i = Array.IndexOf(args, n); return i >= 0 && i + 1 < args.Length ? args[i + 1] : null; }
string appData = Arg("--app-support") ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "TOKPULSE");
string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
string configDir = Environment.GetEnvironmentVariable("CLAUDE_CONFIG_DIR") is { Length: > 0 } e ? e : Arg("--config-dir") ?? Path.Combine(home, ".claude");

using var stdin = Console.OpenStandardInput();
using var ms = new MemoryStream();
stdin.CopyTo(ms);
var input = ms.ToArray();

static bool Present(string k) => !string.IsNullOrEmpty(Environment.GetEnvironmentVariable(k));
static bool Truthy(string k) => Environment.GetEnvironmentVariable(k)?.Trim().ToLowerInvariant() is { Length: > 0 } v && v is not ("0" or "false" or "no" or "off");
static string? MaskedHost(string? raw)
{
    if (string.IsNullOrWhiteSpace(raw)) return null;
    if (!Uri.TryCreate(raw.Contains("://") ? raw : "https://" + raw, UriKind.Absolute, out var u) || u.Host.Length == 0) return null;
    var p = u.Host.Split('.');
    return p.Length == 4 && p.All(x => int.TryParse(x, out _)) ? $"{p[0]}.{p[1]}.*.*" : u.Host.ToLowerInvariant();
}

try
{
    if (JsonNode.Parse(input) is JsonObject o)
    {
        var sid = o["session_id"]?.GetValue<string>() ?? "unknown";
        var digest = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(sid)), 0, 8).ToLowerInvariant();
        var windows = new JsonObject();
        var gateway = false;
        if (o["rate_limits"] is JsonObject rl)
            foreach (var (key, val) in rl)
            {
                if (val is not JsonObject w) continue;
                if (key == "spend_limit") { gateway = true; continue; }      // never treated as subscription quota
                if (w["used_percentage"] is not JsonValue used) continue;
                var entry = new JsonObject { ["usedPercentage"] = used.GetValue<double>() };
                if (w["resets_at"] is JsonValue r) entry["resetsAt"] = r.DeepClone();
                windows[key] = entry;
            }
        var outObj = new JsonObject
        {
            ["schema"] = "tokpulse.statusline/1",
            ["capturedAt"] = DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
            ["configDir"] = configDir,
            ["session"] = digest,
            ["version"] = o["version"]?.DeepClone(),
            ["env"] = new JsonObject
            {
                ["useBedrock"] = Truthy("CLAUDE_CODE_USE_BEDROCK"), ["useVertex"] = Truthy("CLAUDE_CODE_USE_VERTEX"), ["useFoundry"] = Truthy("CLAUDE_CODE_USE_FOUNDRY"),
                ["apiKey"] = Present("ANTHROPIC_API_KEY"), ["authToken"] = Present("ANTHROPIC_AUTH_TOKEN"), ["oauthTokenEnv"] = Present("CLAUDE_CODE_OAUTH_TOKEN"),
                ["baseUrlHost"] = MaskedHost(Environment.GetEnvironmentVariable("ANTHROPIC_BASE_URL")),
            },
            ["rateLimits"] = windows,
            ["gatewaySpendLimit"] = gateway,
        };
        var dir = Path.Combine(appData, "statusline");
        Directory.CreateDirectory(dir);
        var tmp = Path.Combine(dir, $".{digest}.{Environment.ProcessId}.tmp");
        File.WriteAllText(tmp, outObj.ToJsonString());
        File.Move(tmp, Path.Combine(dir, digest + ".json"), overwrite: true);
    }
}
catch { /* capture is best effort; never break the user's status line */ }

// Chain to the original command saved by the installer.
string? cmd = null;
try
{
    var chainFile = Path.Combine(appData, "statusline-chain.json");
    if (File.Exists(chainFile) && JsonNode.Parse(File.ReadAllText(chainFile)) is JsonObject c && c["chains"] is JsonObject chains)
    {
        var key = Arg("--config-dir") ?? configDir;
        var entry = chains[key] as JsonObject ?? chains.FirstOrDefault(kv => string.Equals(kv.Key.Replace('/', '\\'), key.Replace('/', '\\'), StringComparison.OrdinalIgnoreCase)).Value as JsonObject;
        cmd = (entry?["original"] as JsonObject)?["command"]?.GetValue<string>();
    }
}
catch { }
if (string.IsNullOrEmpty(cmd)) return 0;

// Claude Code on Windows runs status line commands with Git Bash when present; do the same, else cmd.exe.
string? bash = new[] { Environment.GetEnvironmentVariable("CLAUDE_CODE_GIT_BASH_PATH"), @"C:\Program Files\Git\bin\bash.exe", @"C:\Program Files (x86)\Git\bin\bash.exe" }
    .FirstOrDefault(p => !string.IsNullOrEmpty(p) && File.Exists(p));
var psi = OperatingSystem.IsWindows() && bash is null ? new ProcessStartInfo("cmd.exe") { ArgumentList = { "/d", "/s", "/c", cmd } }
        : new ProcessStartInfo(bash ?? "/bin/sh") { ArgumentList = { "-c", cmd } };
psi.UseShellExecute = false; psi.RedirectStandardInput = true; psi.CreateNoWindow = true;
try
{
    using var p = Process.Start(psi)!;
    p.StandardInput.BaseStream.Write(input);
    p.StandardInput.Close();
    p.WaitForExit();
    return p.ExitCode;
}
catch { return 0; }
