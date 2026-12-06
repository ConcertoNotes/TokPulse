using System.Text.Json;
using System.Text.Json.Serialization;

namespace TokPulse.Core;

public sealed record PriceTier
{
    public long ThresholdTokens { get; init; }
    public double Input { get; init; }
    public double Output { get; init; }
    public double? CacheWrite5m { get; init; }
    public double? CacheWrite1h { get; init; }
    public double? CacheRead { get; init; }
}

public sealed record ModelPrice
{
    public required string Key { get; init; }
    public string Provider { get; init; } = "";
    public double Input { get; init; }
    public double Output { get; init; }
    public double? CacheWrite5m { get; init; }
    public double? CacheWrite1h { get; init; }
    public double? CacheRead { get; init; }
    public PriceTier? Tier { get; init; }
    public double? FastMultiplier { get; init; }
}

/// Loads protocol/pricing.json (embedded). Same matching rules as the Swift PricingTable.
public sealed class PricingTable
{
    private sealed record FileModel(string Updated, List<ModelPrice> Models);
    public IReadOnlyList<ModelPrice> Models { get; }
    public string Updated { get; }

    public PricingTable(string json)
    {
        var f = JsonSerializer.Deserialize<FileModel>(json, new JsonSerializerOptions { PropertyNameCaseInsensitive = true })
                ?? throw new InvalidDataException("pricing.json");
        Models = f.Models.OrderByDescending(m => m.Key.Length).ToList();
        Updated = f.Updated;
    }

    private static readonly Lazy<PricingTable> _bundled = new(() =>
    {
        using var s = typeof(PricingTable).Assembly.GetManifestResourceStream("pricing.json")
                      ?? throw new InvalidOperationException("pricing.json resource missing");
        using var r = new StreamReader(s);
        return new PricingTable(r.ReadToEnd());
    });
    public static PricingTable Bundled => _bundled.Value;

    public static string Normalize(string raw)
    {
        var s = raw.Trim().ToLowerInvariant();
        var br = s.IndexOf('['); if (br >= 0) s = s[..br];
        var slash = s.LastIndexOf('/'); if (slash >= 0) s = s[(slash + 1)..];
        foreach (var p in new[] { "global.", "us.", "eu.", "apac.", "jp.", "au." }) if (s.StartsWith(p)) s = s[p.Length..];
        if (s.StartsWith("anthropic.")) s = s["anthropic.".Length..];
        var at = s.IndexOf('@'); if (at >= 0) s = s[..at];
        s = RegexCache.VersionSuffix.Replace(s, "");
        s = RegexCache.DateSuffix.Replace(s, "");
        s = RegexCache.IsoDateSuffix.Replace(s, "");
        return s.Replace('.', '-').Replace('_', '-');
    }

    /// Exact key, or the longest key followed by "-<letter>". A following digit is another version → no price.
    public ModelPrice? PriceFor(string model)
    {
        var n = Normalize(model);
        foreach (var m in Models)
        {
            if (n == m.Key) return m;
            if (n.StartsWith(m.Key + "-") && n.Length > m.Key.Length + 1 && char.IsLetter(n[m.Key.Length + 1])) return m;
        }
        return null;
    }

    public double? Cost(string model, TokenCounts t, bool longContext = false)
    {
        var p = PriceFor(model);
        if (p is null) return null;
        double input = p.Input, output = p.Output;
        double? w5 = p.CacheWrite5m, w1 = p.CacheWrite1h, rd = p.CacheRead;
        if (longContext && p.Tier is { } tier)
        {
            input = tier.Input; output = tier.Output; w5 = tier.CacheWrite5m; w1 = tier.CacheWrite1h; rd = tier.CacheRead;
        }
        double c = t.Input * input + t.Output * output
                 + t.CacheWrite5m * (w5 ?? input * 1.25)
                 + t.CacheWrite1h * (w1 ?? input * 2)
                 + t.CacheRead * (rd ?? input * 0.1);
        return c / 1_000_000.0;
    }

    public bool IsLongContext(string model, long promptTokens) => PriceFor(model)?.Tier is { } t && promptTokens > t.ThresholdTokens;
}
