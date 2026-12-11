using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace TokPulse.Core;

public static class Redact
{
    /// "alice.smith@gmail.com" -> "a***h@gmail.com"
    public static string? Email(string? raw)
    {
        if (string.IsNullOrEmpty(raw)) return null;
        var at = raw.IndexOf('@');
        if (at <= 0) return null;
        var local = raw[..at];
        var last = local.Length > 2 ? local[^1].ToString() : "";
        return $"{local[0]}***{last}@{raw[(at + 1)..]}";
    }

    /// Host only — never path, query or user-info. IPv4 partially masked.
    public static string? HostFromUrl(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        var s = raw.Contains("://") ? raw : "https://" + raw;
        if (!Uri.TryCreate(s, UriKind.Absolute, out var u) || string.IsNullOrEmpty(u.Host)) return null;
        return MaskHost(u.Host);
    }

    public static string MaskHost(string host)
    {
        var p = host.Split('.');
        if (p.Length == 4 && p.All(x => int.TryParse(x, out _))) return $"{p[0]}.{p[1]}.*.*";
        return host.ToLowerInvariant();
    }

    public static string Hash(string s)
    {
        var d = SHA256.HashData(Encoding.UTF8.GetBytes(s));
        return Convert.ToHexString(d, 0, 8).ToLowerInvariant();
    }

    /// Prettifies what the client reported ("claude_max_20x" → "Max 20x"); never maps plans to quota sizes.
    public static string? PlanLabel(string? raw)
    {
        if (string.IsNullOrEmpty(raw)) return null;
        var s = raw.ToLowerInvariant();
        foreach (var p in new[] { "claude_", "chatgpt_" }) if (s.StartsWith(p)) s = s[p.Length..];
        return string.Join(" ", s.Split('_').Where(w => w.Length > 0).Select(w =>
            w.All(char.IsDigit) || (w.EndsWith('x') && w[..^1].All(char.IsDigit)) ? w : char.ToUpperInvariant(w[0]) + w[1..]));
    }
}

/// File locations. Windows defaults; `ForCurrentOS` also works on macOS/Linux so the core can be tested anywhere.
public sealed record TokPulsePaths
{
    public required string Home { get; init; }
    public required string AppData { get; init; }          // TOKPULSE data dir
    public required string ClaudeDesktopDir { get; init; }
    public required string ManagedClaudeSettings { get; init; }

    public static TokPulsePaths ForCurrentOS(string? appDataOverride = null)
    {
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        if (OperatingSystem.IsWindows())
        {
            var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            var roaming = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
            return new TokPulsePaths
            {
                Home = home,
                AppData = appDataOverride ?? Path.Combine(local, "TOKPULSE"),
                ClaudeDesktopDir = Path.Combine(roaming, "Claude"),
                ManagedClaudeSettings = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "ClaudeCode", "managed-settings.json"),
            };
        }
        var lib = Path.Combine(home, "Library", "Application Support");
        return new TokPulsePaths
        {
            Home = home,
            AppData = appDataOverride ?? Path.Combine(lib, "TOKPULSE-win-port"),
            ClaudeDesktopDir = Path.Combine(lib, "Claude"),
            ManagedClaudeSettings = "/Library/Application Support/ClaudeCode/managed-settings.json",
        };
    }

    public string StatusLineDir => Path.Combine(AppData, "statusline");
    public string StatusLineChainFile => Path.Combine(AppData, "statusline-chain.json");
    public string BackupsDir => Path.Combine(AppData, "backups");
    public string DatabaseFile => Path.Combine(AppData, "usage.sqlite");
    public string QuotaCacheFile => Path.Combine(AppData, "quota-cache.json");
    public string SettingsFile => Path.Combine(AppData, "settings.json");
    public string DefaultClaudeConfigDir => Path.Combine(Home, ".claude");
    public string DefaultCodexHome => Path.Combine(Home, ".codex");

    public string ClaudeGlobalState(string configDir) =>
        PathEq(configDir, DefaultClaudeConfigDir) ? Path.Combine(Home, ".claude.json") : Path.Combine(configDir, ".claude.json");

    // Git Bash passes forward slashes to the status line helper; detection uses native paths.
    // Compare path identities, including old captures and opt-outs saved with the other spelling.
    public static bool PathEq(string a, string b)
    {
        if (string.IsNullOrWhiteSpace(a) || string.IsNullOrWhiteSpace(b)) return false;
        try
        {
            return string.Equals(Path.TrimEndingDirectorySeparator(Path.GetFullPath(a)), Path.TrimEndingDirectorySeparator(Path.GetFullPath(b)),
                                 OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal);
        }
        catch (ArgumentException) { return false; }
        catch (NotSupportedException) { return false; }
        catch (PathTooLongException) { return false; }
    }

    public void EnsureDirectories()
    {
        foreach (var d in new[] { AppData, StatusLineDir, BackupsDir }) Directory.CreateDirectory(d);
    }
}

public static class Json
{
    public static JsonObject? Load(string path)
    {
        try
        {
            if (!File.Exists(path)) return null;
            using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            return JsonNode.Parse(fs, documentOptions: new JsonDocumentOptions { AllowTrailingCommas = true }) as JsonObject;
        }
        catch { return null; }
    }

    public static void WriteAtomically(string path, string content)
    {
        var dir = Path.GetDirectoryName(path)!;
        Directory.CreateDirectory(dir);
        var tmp = Path.Combine(dir, $".{Path.GetFileName(path)}.{Guid.NewGuid():N}.tmp");
        File.WriteAllText(tmp, content, new UTF8Encoding(false));
        File.Move(tmp, path, overwrite: true);
    }

    public static void WriteAtomically(string path, JsonNode node) =>
        WriteAtomically(path, node.ToJsonString(new JsonSerializerOptions { WriteIndented = true, Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping }));

    public static string? Str(this JsonObject? o, string k)
    {
        if (o?[k] is JsonValue v && v.TryGetValue<string>(out var s) && s.Length > 0) return s;
        return null;
    }

    public static JsonObject? Obj(this JsonObject? o, string k) => o?[k] as JsonObject;

    public static double? Num(this JsonObject? o, string k)
    {
        if (o?[k] is not JsonValue v) return null;
        var el = v.GetValue<JsonElement>();
        return el.ValueKind switch
        {
            JsonValueKind.Number => el.GetDouble(),
            JsonValueKind.String when double.TryParse(el.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, out var d) => d,
            _ => null,
        };
    }

    public static bool? Bool(this JsonObject? o, string k)
    {
        if (o?[k] is not JsonValue v) return null;
        var el = v.GetValue<JsonElement>();
        return el.ValueKind switch
        {
            JsonValueKind.True => true,
            JsonValueKind.False => false,
            JsonValueKind.String => el.GetString()?.ToLowerInvariant() is "1" or "true" or "yes",
            JsonValueKind.Number => el.GetDouble() != 0,
            _ => null,
        };
    }
}

public static class DateParse
{
    public static DateTimeOffset? Iso(string? s) =>
        s is not null && DateTimeOffset.TryParse(s, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var d) ? d : null;

    public static DateTimeOffset? Epoch(double d)
    {
        var millis = d > 1e11 ? d : d * 1000;
        return double.IsFinite(millis) && millis > 0 && millis < 253_402_300_800_000
            ? DateTimeOffset.FromUnixTimeMilliseconds((long)millis) : null;
    }

    public static DateTimeOffset? Flexible(JsonNode? n)
    {
        if (n is not JsonValue v) return null;
        var el = v.GetValue<JsonElement>();
        if (el.ValueKind == JsonValueKind.Number) return Epoch(el.GetDouble());
        if (el.ValueKind == JsonValueKind.String)
        {
            var s = el.GetString();
            return Iso(s) ?? (double.TryParse(s, NumberStyles.Float, CultureInfo.InvariantCulture, out var d) ? Epoch(d) : null);
        }
        return null;
    }
}

public static class EnvTruthy
{
    public static bool IsTrue(string? v)
    {
        if (string.IsNullOrWhiteSpace(v)) return false;
        return v.Trim().ToLowerInvariant() is not ("0" or "false" or "no" or "off");
    }
}

/// 64-bit FNV-1a over UTF-8 (identical to the Swift implementation).
public static class Fnv
{
    public static long Hash64(string s)
    {
        ulong h = 0xcbf29ce484222325;
        foreach (var b in Encoding.UTF8.GetBytes(s)) { h ^= b; h *= 0x100000001b3; }
        return unchecked((long)h);
    }
}

internal static class RegexCache
{
    public static readonly Regex VersionSuffix = new(@"-v\d+(:\d+)?$", RegexOptions.Compiled);
    public static readonly Regex DateSuffix = new(@"-\d{8}$", RegexOptions.Compiled);
    public static readonly Regex IsoDateSuffix = new(@"-\d{4}-\d{2}-\d{2}$", RegexOptions.Compiled);
}
