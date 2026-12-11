using Microsoft.Data.Sqlite;

namespace TokPulse.Core;

internal static class ClientUsageSqlite
{
    public static long? Read(string path, ProviderFamily family, long position, Action<ClientUsageRecord?> collect)
    {
        var options = new SqliteConnectionStringBuilder { DataSource = path, Mode = SqliteOpenMode.ReadOnly, Pooling = false };
        using var db = new SqliteConnection(options.ToString());
        db.Open();
        return family switch
        {
            ProviderFamily.OpenCode => ReadOpenCode(db, position, collect),
            ProviderFamily.Devin => ReadDevin(db, collect),
            _ => null,
        };
    }

    private static long ReadOpenCode(SqliteConnection db, long position, Action<ClientUsageRecord?> collect)
    {
        using var command = db.CreateCommand();
        command.CommandTimeout = 1;
        command.CommandText = """
            SELECT time_updated, json_object('id', id, 'role', 'assistant',
                'time', json_extract(data, '$.time'), 'modelID', json_extract(data, '$.modelID'),
                'tokens', json_extract(data, '$.tokens'))
            FROM message WHERE time_updated >= $position
                AND CASE WHEN json_valid(data) THEN json_extract(data, '$.role') = 'assistant'
                    AND json_extract(data, '$.time.completed') IS NOT NULL ELSE 0 END
            """;
        command.Parameters.AddWithValue("$position", position);
        using var rows = command.ExecuteReader();
        while (rows.Read())
        {
            position = Math.Max(position, rows.GetInt64(0));
            if (ClientUsageIngestor.Parse(rows.GetString(1)) is { } row) collect(ClientUsageRecord.OpenCode(row));
        }
        return position;
    }

    private static long ReadDevin(SqliteConnection db, Action<ClientUsageRecord?> collect)
    {
        using var command = db.CreateCommand();
        command.CommandTimeout = 1;
        command.CommandText = "SELECT name FROM pragma_table_info('message_nodes')";
        var date = "NULL";
        using (var schema = command.ExecuteReader())
            while (schema.Read())
                if (schema.GetString(0) is "created_at" or "timestamp" or "time") date = "n." + schema.GetString(0);

        command.CommandText = $"""
            SELECT n.session_id, s.model, json_object(
                'kind', 'node', 'timestamp', {date}, 'node', json_object(
                    'id', n.node_id, 'message', json_object(
                        'role', 'assistant', 'message_id', json_extract(n.chat_message, '$.message_id'),
                        'created_at', json_extract(n.chat_message, '$.created_at'),
                        'timestamp', json_extract(n.chat_message, '$.timestamp'),
                        'metadata', json_object(
                            'request_id', json_extract(n.chat_message, '$.metadata.request_id'),
                            'created_at', json_extract(n.chat_message, '$.metadata.created_at'),
                            'model', json_extract(n.chat_message, '$.metadata.model'),
                            'metrics', json_extract(n.chat_message, '$.metadata.metrics')
                        )
                    )
                )
            )
            FROM message_nodes n JOIN sessions s ON s.id = n.session_id
            WHERE CASE WHEN json_valid(n.chat_message) THEN json_extract(n.chat_message, '$.role') = 'assistant'
                AND json_extract(n.chat_message, '$.metadata.metrics.input_tokens') IS NOT NULL ELSE 0 END
            """;
        using var rows = command.ExecuteReader();
        while (rows.Read())
            if (ClientUsageIngestor.Parse(rows.GetString(2)) is { } row)
                collect(ClientUsageRecord.Devin(row, rows.GetString(0), rows.IsDBNull(1) ? null : rows.GetString(1)));
        return 0;
    }
}

internal static class DshArchive
{
    public static string? Read(string path, string home)
    {
        var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        var programs = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        string[] candidates = OperatingSystem.IsWindows()
            ? new[] { Path.Combine(local, "Programs"), local, programs }.Where(dir => dir.Length > 0)
                .SelectMany(dir => new[] {
                    Path.Combine(dir, "DeepSeek Harness", "resources", "runtime", "primary-runtime", "dependencies", "node", "node.exe"),
                    Path.Combine(dir, "DeepSeek Harness", "resources", "runtime", "primary-runtime", "dependencies", "node", "bin", "node.exe")
                }).ToArray()
            : ["/Applications/DeepSeek Harness.app/Contents/Resources/runtime/primary-runtime/dependencies/node/bin/node"];
        var node = candidates.FirstOrDefault(File.Exists) ?? ProcessRunner.Locate("node", home);
        if (node is null) return null;
        var env = new Dictionary<string, string?> { ["NODE_OPTIONS"] = null };
        var output = ProcessRunner.Run(node, ["--input-type=module", "-e", Projection.Value, "--", path], env, home, TimeSpan.FromSeconds(8));
        return output is { Status: 0 } ? output.Value.Stdout : null;
    }

    private static readonly Lazy<string> Projection = new(() =>
    {
        using var stream = typeof(DshArchive).Assembly.GetManifestResourceStream("dsh-history.mjs")!;
        using var reader = new StreamReader(stream);
        return reader.ReadToEnd();
    });
}
