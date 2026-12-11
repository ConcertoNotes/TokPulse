import Foundation
import SQLite3

enum ClientUsageSQLite {
    /// Query the clients' databases read-only and project usage fields before returning data to the app.
    static func read(_ url: URL, family: ProviderFamily, after position: Int64,
                     collect: (ClientUsageRecord?) -> Void) -> Int64? {
        var db: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        defer { if let db { sqlite3_close(db) } }
        guard status == SQLITE_OK, let db else { return nil }
        sqlite3_busy_timeout(db, 100)
        func prepare(_ sql: String) -> OpaquePointer? {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
            return statement
        }

        var cursor = position
        switch family {
        case .openCode:
            // Keep the boundary inclusive: multiple records can share the same millisecond.
            guard let st = prepare("""
                SELECT time_updated, json_object('id', id, 'role', 'assistant',
                    'time', json_extract(data, '$.time'), 'modelID', json_extract(data, '$.modelID'),
                    'tokens', json_extract(data, '$.tokens'))
                FROM message WHERE time_updated >= ?1
                    AND CASE WHEN json_valid(data) THEN json_extract(data, '$.role') = 'assistant'
                        AND json_extract(data, '$.time.completed') IS NOT NULL ELSE 0 END
                """) else { return nil }
            defer { sqlite3_finalize(st) }
            sqlite3_bind_int64(st, 1, position)
            var result = sqlite3_step(st)
            while result == SQLITE_ROW {
                cursor = max(cursor, sqlite3_column_int64(st, 0))
                if let row = object(st, column: 1) { collect(ClientUsageRecord.openCode(row)) }
                result = sqlite3_step(st)
            }
            return result == SQLITE_DONE ? cursor : nil

        case .devin:
            guard let schema = prepare("SELECT name FROM pragma_table_info('message_nodes')") else { return nil }
            var dateColumn = "NULL"
            while sqlite3_step(schema) == SQLITE_ROW {
                if let name = text(schema, column: 0), ["created_at", "timestamp", "time"].contains(name) {
                    dateColumn = "n.\(name)"
                }
            }
            sqlite3_finalize(schema)

            guard let st = prepare("""
                SELECT n.session_id, s.model, json_object(
                    'kind', 'node', 'timestamp', \(dateColumn), 'node', json_object(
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
                """) else { return nil }
            defer { sqlite3_finalize(st) }
            var result = sqlite3_step(st)
            while result == SQLITE_ROW {
                if let session = text(st, column: 0), let row = object(st, column: 2) {
                    collect(ClientUsageRecord.devin(row, session: session, fallbackModel: text(st, column: 1)))
                }
                result = sqlite3_step(st)
            }
            return result == SQLITE_DONE ? 0 : nil
        default:
            return nil
        }
    }

    private static func object(_ st: OpaquePointer?, column: Int32) -> [String: Any]? {
        text(st, column: column).flatMap { ClientUsageIngestor.object(Data($0.utf8)) }
    }

    private static func text(_ st: OpaquePointer?, column: Int32) -> String? {
        sqlite3_column_text(st, column).map { String(cString: $0) }
    }
}

enum DshArchive {
    private static let bundledNode = "/DeepSeek Harness.app/Contents/Resources/runtime/primary-runtime/dependencies/node/bin/node"
    static func read(_ url: URL, home: URL) -> Data? {
        let candidates = ["/Applications" + bundledNode, home.path + "/Applications" + bundledNode]
        guard let node = ProcessRunner.locate("node", home: home, extra: candidates) else { return nil }
        guard let script = Bundle.module.url(forResource: "dsh-history", withExtension: "mjs") else { return nil }
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "NODE_OPTIONS")
        guard let result = ProcessRunner.run(node, ["--", script.path, url.path], env: environment, timeout: 8),
              result.status == 0 else { return nil }
        return result.stdout
    }
}
