using System.Globalization;
using System.Text;

namespace TokPulse.Core;

internal static class CursorUsageCsv
{
    public static List<ClientUsageRecord> Read(string path)
    {
        try
        {
            using var file = File.OpenRead(path);
            if (file.Length > 64 * 1024 * 1024) throw new IOException();
            using var reader = new StreamReader(file, new UTF8Encoding(false, true));
            return Parse(reader);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or DecoderFallbackException)
        {
            throw new FormatException("无法读取此 CSV 文件", e);
        }
    }

    private static List<ClientUsageRecord> Parse(TextReader text)
    {
        using var rows = Rows(text).GetEnumerator();
        const string invalidColumns = "请选择含日期、模型及 Token 明细的 Cursor 用量 CSV";
        if (!rows.MoveNext()) throw new FormatException(invalidColumns);
        var keys = rows.Current.Select(value => new string(value.ToLowerInvariant().Where(char.IsLetter).ToArray())).ToArray();
        int Index(params string[] names) => Array.FindIndex(keys, names.Contains);
        int stampIndex = Index("date", "dateutc", "timestamp"), modelIndex = Index("model"), outputIndex = Index("output", "outputtokens");
        int withWrite = Index("inputwcachewrite", "inputwithcachewrite");
        int noWrite = Index("inputwocachewrite", "inputwithoutcachewrite", "inputtokens", "input");
        int inputIndex = noWrite < 0 ? withWrite : noWrite;
        if (stampIndex < 0 || modelIndex < 0 || outputIndex < 0 || inputIndex < 0) throw new FormatException(invalidColumns);
        int explicitWrite = Index("cachewrite", "cachewritetokens"), cacheRead = Index("cacheread", "cachereadtokens");
        int idIndex = Index("eventid", "requestid", "id");

        var result = new List<ClientUsageRecord>();
        var occurrences = new Dictionary<string, int>(StringComparer.Ordinal);
        while (rows.MoveNext())
        {
            var row = rows.Current;
            string? Text(int index) => index >= 0 && index < row.Length && row[index].Trim() is { Length: > 0 } value ? value : null;
            long? Number(int index) => long.TryParse(Text(index)?.Replace(",", ""), NumberStyles.Integer, CultureInfo.InvariantCulture, out var value)
                && value is >= 0 and <= 1_000_000_000_000 ? value : null;
            if (Date(Text(stampIndex)) is not { } stamp || Text(modelIndex) is not { } model
                || Number(inputIndex) is not { } rawInput || Number(outputIndex) is not { } output) continue;
            var write = Number(explicitWrite) ?? (inputIndex != withWrite && Number(withWrite) is { } with ? Math.Max(0, with - rawInput) : 0);
            var plainInput = inputIndex == withWrite ? rawInput - write : rawInput;
            if (ClientUsageRecord.Counts(plainInput, output, Number(cacheRead) ?? 0, write) is not { } tokens) continue;
            var identity = $"{stamp.ToUnixTimeMilliseconds()}:{model}:{tokens.Input}:{tokens.Output}:{tokens.CacheRead}:{tokens.CacheWrite}";
            int occurrence = occurrences[identity] = occurrences.GetValueOrDefault(identity) + 1;
            var id = Text(idIndex) is { } recorded ? $"id:{recorded}" : $"row:{identity}:{occurrence}";
            result.Add(new ClientUsageRecord(id, stamp, model, tokens));
        }
        if (result.Count == 0) throw new FormatException("CSV 中没有可导入的 Cursor Token 记录");
        return result;
    }

    private static DateTimeOffset? Date(string? text)
    {
        if (text is null) return null;
        if (long.TryParse(text, NumberStyles.Integer, CultureInfo.InvariantCulture, out var unix))
            return ClientUsageRecord.Epoch(unix);
        var utc = text.Replace(" UTC", "Z", StringComparison.Ordinal);
        return DateTimeOffset.TryParse(utc, CultureInfo.InvariantCulture, DateTimeStyles.AssumeLocal, out var stamp) ? stamp : null;
    }

    // RFC 4180 quoting, including commas/newlines inside fields and doubled quotes.
    private static IEnumerable<string[]> Rows(TextReader text)
    {
        var row = new List<string>();
        var value = new StringBuilder();
        bool quoted = false;
        int code;
        while ((code = text.Read()) != -1)
        {
            var ch = (char)code;
            if (ch == '"')
            {
                if (quoted && text.Peek() == '"') { text.Read(); value.Append(ch); }
                else quoted = !quoted;
            }
            else if (!quoted && ch is ',' or '\r' or '\n')
            {
                row.Add(value.ToString());
                value.Clear();
                if (ch != ',')
                {
                    if (ch == '\r' && text.Peek() == '\n') text.Read();
                    yield return row.ToArray();
                    row.Clear();
                }
            }
            else value.Append(ch);
        }
        if (!quoted && (row.Count > 0 || value.Length > 0))
        {
            row.Add(value.ToString());
            yield return row.ToArray();
        }
    }
}
