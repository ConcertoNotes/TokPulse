using System.Text.Json;
using Microsoft.Data.Sqlite;
using TokPulse.Core;
using Xunit;

namespace TokPulse.Core.Tests;

public class ClientUsageTests
{
    [Fact] public void ExternalHistoriesAndCursorImportAreIdempotent()
    {
        using var fixture = JsonDocument.Parse(File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "Fixtures", "client-usage.json")));
        var root = fixture.RootElement;
        var home = Directory.CreateTempSubdirectory("tokpulse-clients-");
        string Prepare(string path)
        {
            var file = Path.Combine(home.FullName, path);
            Directory.CreateDirectory(Path.GetDirectoryName(file)!);
            return file;
        }
        try
        {
            foreach (var file in root.GetProperty("files").EnumerateObject())
                File.WriteAllText(Prepare(file.Name), file.Value.GetString()!);
            foreach (var database in root.GetProperty("databases").EnumerateObject())
            {
                using var db = new SqliteConnection(new SqliteConnectionStringBuilder { DataSource = Prepare(database.Name), Pooling = false }.ToString());
                db.Open();
                using var command = db.CreateCommand();
                command.CommandText = string.Join("\n", database.Value.EnumerateArray().Select(sql => sql.GetString()));
                command.ExecuteNonQuery();
            }
            var csv = Prepare("cursor.csv");
            File.WriteAllText(csv, root.GetProperty("cursorCsv").GetString()!);
            using var store = new UsageStore(null);
            var ingestor = new ClientUsageIngestor(store, PricingTable.Bundled, home.FullName, new Dictionary<string, string>());
            Assert.Equal(9, ingestor.Scan());
            Assert.Equal(2, ingestor.ImportCursor(csv));
            Assert.Equal(0, ingestor.Scan());
            Assert.Equal(0, ingestor.ImportCursor(csv));

            var now = new DateTimeOffset(2026, 12, 11, 12, 0, 0, TimeSpan.Zero);
            var query = new UsageQuery(store, PricingTable.Bundled, TimeZoneInfo.Utc);
            var keys = new Dictionary<string, ProviderFamily>
            {
                ["antigravity"] = ProviderFamily.Antigravity, ["cursor"] = ProviderFamily.Cursor, ["dsh"] = ProviderFamily.Dsh,
                ["gemini-cli"] = ProviderFamily.Gemini, ["kimi-code"] = ProviderFamily.Kimi, ["opencode"] = ProviderFamily.OpenCode,
                ["copilot-cli"] = ProviderFamily.Copilot, ["devin"] = ProviderFamily.Devin,
            };
            var total = 0L;
            foreach (var expected in root.GetProperty("expected").EnumerateObject())
            {
                var tokens = expected.Value.GetInt64();
                Assert.Equal(tokens, query.Summary(keys[expected.Name], now).Today.Total);
                total += tokens;
            }
            Assert.Equal(total, query.TodayTokens(now));
            Assert.Equal(total, query.RecentActivity(null, now)[^1].Tokens.Total);

            var invalid = Prepare("invalid.csv");
            File.WriteAllText(invalid, "Date,Model,Cost\n2026-12-11T08:30:00Z,example,1\n");
            Assert.Throws<FormatException>(() => ingestor.ImportCursor(invalid));
            Assert.Equal(total, query.TodayTokens(now));

            var log = Prepare(".copilot/session-state/session/events.jsonl");
            File.AppendAllText(log, """{"id":"new-call","type":"session.usage_record","timestamp":"2026-12-11T09:30:00Z","data":{"usage":{"inputTokens":10,"outputTokens":2}}}""");
            Assert.Equal(0, ingestor.Scan());
            File.AppendAllText(log, "\n");
            Assert.Equal(1, ingestor.Scan());
            Assert.Equal(total + 12, query.TodayTokens(now));
        }
        finally { home.Delete(recursive: true); }
    }
}
